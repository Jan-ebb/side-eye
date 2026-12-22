import AppKit
import ApplicationServices
import SwiftUI

private let fixtureMode = CommandLine.arguments.contains("--ui-check") ||
    CommandLine.arguments.contains("--cockpit-check") ||
    CommandLine.arguments.contains("--settings-check") || CommandLine.arguments.contains("--welcome-check") ||
    CommandLine.arguments.contains("--board-check")

/// The one call that still takes the front for an app without a Dock icon. Apple marks it as
/// deprecated in favour of `activate()`, which asks and is refused; reaching it through a protocol
/// keeps the build free of that warning.
@MainActor
protocol FrontTaking {
    func activate(ignoringOtherApps flag: Bool)
}
extension NSApplication: FrontTaking {}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = SessionStore(defaults: fixtureMode ? nil : .standard)
    private let defaults = UserDefaults.standard
    private lazy var preferences = PreferencesModel(store: store, defaults: fixtureMode ? nil : .standard)
    private var preferencesWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    private var overlay: OverlayController?
    private var cockpit: CockpitController?
    private var board: BoardController?
    /// Which of the sidebar, the cockpit and the board are on screen: working chats get fresh summaries
    /// while any of them is.
    private var watchers: Set<String> = []
    private var scanner: SessionScanner?
    private var hotkeys: Hotkeys?
    private var statusItem: NSStatusItem?
    private var wakeToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--self-test") {
            SelfChecks.run()
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--brief-check") {
            SelfChecks.checkLiveBriefs()
            return
        }
        if CommandLine.arguments.contains("--diagnostics") {
            SelfChecks.diagnoseLiveSources()
            return
        }
        if fixtureMode {
            let darkPreview = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_APPEARANCE"] == "dark"
            NSApp.appearance = NSAppearance(named: darkPreview ? .darkAqua : .aqua)
        }
        NSApp.mainMenu = Self.mainMenu(target: self, settings: #selector(showSettings), quit: #selector(quit),
                                       board: #selector(openBoard))

        if CommandLine.arguments.contains("--settings-check") {
            loadSettingsFixture()
            return
        }
        if CommandLine.arguments.contains("--welcome-check") {
            showWelcome()
            return
        }

        let placementDefaults = fixtureMode
            ? UserDefaults(suiteName: "side-eye.fixture.\(ProcessInfo.processInfo.processIdentifier)")
            : defaults
        let overlay = OverlayController(store: store, placementDefaults: placementDefaults)
        self.overlay = overlay
        overlay.onOpen = { [weak self] in self?.open($0) }
        overlay.onHide = { [weak self] in self?.hide($0) }
        overlay.onLater = { [weak self] in self?.toggleLater($0) }
        overlay.onHideMarked = { [weak self] in self?.hide($0) }
        overlay.onLaterMarked = { [weak self] in self?.toggleLater($0) }
        overlay.onShowWelcome = { [weak self] in self?.showWelcome() }
        overlay.onCheckForUpdates = { [weak self] in self?.checkForUpdates() }
        overlay.onWatching = { [weak self] in self?.watch("sidebar", $0) }
        overlay.onQuit = { NSApp.terminate(nil) }
        overlay.onRestoreArchived = { [weak self] in self?.restoreArchived($0) }
        overlay.onArchiveRead = { [weak self] in self?.archiveRead() }
        overlay.onUndo = { [weak self] in self?.undoHide() }
        overlay.onShowSettings = { [weak self] in self?.showSettings() }
        overlay.onShowUsage = { [weak self] in self?.preferences.setUsageFetch($0, enabled: true) }
        // The fixture windows show invented usage and never read the person's files or fetch.
        if fixtureMode { UsageCenter.shared.fixture = Self.fixtureUsage() }
        overlay.onShowSummarySettings = { [weak self] in
            self?.preferences.selection = .general
            self?.showSettings()
        }
        overlay.onInstallUpdate = { [weak self] in self?.preferences.installUpdate() }
        overlay.onExpand = { [weak self] in self?.showCockpit(selecting: $0) }
        overlay.onShowBoard = { [weak self] in self?.openBoard() }
        let cockpit = CockpitController(store: store, defaults: placementDefaults,
                                        projects: fixtureMode ? SelfChecks.sampleProjects() : nil,
                                        briefs: fixtureMode ? SelfChecks.sampleBriefs() : nil)
        self.cockpit = cockpit
        cockpit.onOpen = { [weak self] in self?.open($0) }
        cockpit.onHide = { [weak self] in self?.hide($0) }
        cockpit.onLater = { [weak self] in self?.toggleLater($0) }
        cockpit.onTogglePin = { [weak overlay] in overlay?.togglePin($0) }
        cockpit.onUndo = { [weak self] in self?.undoHide() }
        cockpit.onShowSettings = { [weak self] in self?.showSettings() }
        cockpit.onWatching = { [weak self] in self?.watch("cockpit", $0) }
        cockpit.onBoard = { [weak self] in self?.openBoard() }
        let board = BoardController(store: store, defaults: placementDefaults, projects: cockpit.projects,
                                    briefs: cockpit.briefs, remembersFrame: !fixtureMode)
        self.board = board
        board.onOpen = { [weak self] in self?.open($0) }
        board.onHide = { [weak self] sessions in
            if sessions.count == 1 { self?.hide(sessions[0]) } else { self?.hide(sessions) }
        }
        board.onLater = { [weak self] sessions in
            if sessions.count == 1 { self?.toggleLater(sessions[0]) } else { self?.toggleLater(sessions) }
        }
        // No app takes a reply from outside, so an answer goes to the clipboard and the chat opens for it.
        board.onAnswer = { [weak self, weak overlay] answer, session in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(answer, forType: .string)
            self?.open(session)
            overlay?.report("Copied “\(answer)”. Paste it into the chat.")
        }
        board.onShowSettings = { [weak self] in self?.showSettings() }
        board.onReport = { [weak overlay] in overlay?.report($0) }
        board.onTogglePin = { [weak overlay] in overlay?.togglePin($0) }
        board.onUndo = { [weak self] in self?.undoHide() }
        board.onWatching = { [weak self] in self?.watch("board", $0) }
        cockpit.onCollapse = { [weak self] id in
            guard let self, let overlay = self.overlay else { return }
            overlay.show(keyboard: true)
            if let id, self.store.shownRows.contains(where: { $0.id == id }) { self.store.selectedID = id }
        }
        preferences.onEdgeVisibility = { [weak overlay] in overlay?.setEdgeVisible($0) }
        preferences.onMuteNudges = { [weak overlay] in overlay?.clearAttentionNudge() }
        preferences.onAction = { [weak self] in self?.performPreferenceAction($0) }
        preferences.onCodexBriefs = { [weak cockpit] on in if on { cockpit?.refreshBriefs() } }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.righthalf.inset.filled", accessibilityDescription: "Side Eye")
        item.button?.image?.isTemplate = true
        item.button?.toolTip = "Side Eye chats"
        item.menu = makeStatusMenu()
        statusItem = item

        hotkeys = Hotkeys { [weak self] in self?.useShortcut($0) }
        preferences.unavailableShortcuts = Set(hotkeys?.unavailable ?? [])
        overlay.start(edgeVisible: preferences.edgeVisible)
        // SIDE_EYE_COCKPIT_SNAPSHOT=<file.png>: opens the cockpit on your real chats once they are read, draws
        // it into that file and quits. A check of the real thing, for when the screen can't be captured.
        if let path = ProcessInfo.processInfo.environment["SIDE_EYE_COCKPIT_SNAPSHOT"], !fixtureMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                cockpit.closesWhenLeft = false
                cockpit.show()
                let wait = Double(ProcessInfo.processInfo.environment["SIDE_EYE_COCKPIT_SNAPSHOT_WAIT"] ?? "") ?? 4
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    cockpit.render(to: URL(fileURLWithPath: path))
                    NSApp.terminate(nil)
                }
            }
        }
        if CommandLine.arguments.contains("--cockpit-check") {
            SelfChecks.checkCockpitWindow(cockpit, store: store)
            return
        }
        if CommandLine.arguments.contains("--board-check") {
            SelfChecks.checkBoardWindow(board, store: store)
            return
        }
        if CommandLine.arguments.contains("--ui-check") {
            overlay.start(edgeVisible: true)
            SelfChecks.checkOverlay(overlay, store: store, missing: hotkeys?.unavailable ?? [])
            return
        }
        store.chatHistory = ChatHistory()
        let scanner = SessionScanner(receive: { [weak self] sessions in
            self?.store.ingest(sessions)
        }, receiveSummaries: { [weak self] sessions in
            self?.store.applySummaries(from: sessions)
        }, receiveGrokAgents: { [weak self] agents in
            self?.store.setGrokRoster(agents)
        })
        self.scanner = scanner
        scanner.start()
        if !watchers.isEmpty { scanner.setWatching(true) }
        UsageCenter.shared.start()
        board.restoreIfNeeded()
        showWelcomeOnFirstRun()
        preferences.startUpdateChecks()
        wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scanner?.refresh() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys?.stop()
        if let wakeToken { NSWorkspace.shared.notificationCenter.removeObserver(wakeToken) }
    }

    /// A click on the Dock icon, which Side Eye has while the board is open, brings the board back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        board?.show()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        board?.prepareForTermination()
        guard let scanner else { return .terminateNow }
        Task {
            await scanner.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let entries: [(String, Selector?, String)] = [
            ("Show chats", #selector(showSessions), ""),
            ("Open Cockpit", #selector(openCockpit), ""),
            ("Open Board", #selector(openBoard), "b"),
            ("Show Archive", #selector(showArchive), ""),
            ("Add chat link…", #selector(addSessionLink), ""),
            ("Show Usage", #selector(showUsage), ""),
            ("Settings", #selector(showSettings), ","),
            ("Check for Updates", #selector(checkForUpdates), ""),
            ("Welcome to Side Eye", #selector(showWelcome), ""),
        ]
        for (title, action, key) in entries {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Side Eye", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    /// Invented readings for the fixture modes: one app of each kind the Usage tab draws.
    static func fixtureUsage(now: Date = Date()) -> [UsageReport] {
        [
            UsageReport(source: .codex, plan: "Pro plan", meters: [
                UsageMeter(label: "5-hour", usedPercent: 18, resetsAt: now.addingTimeInterval(2 * 3600)),
                UsageMeter(label: "Weekly", usedPercent: 46, resetsAt: now.addingTimeInterval(4 * 86400)),
            ], credits: "1,250 credits left", readAt: now.addingTimeInterval(-300)),
            UsageReport(source: .claude, plan: "Max plan", meters: [
                UsageMeter(label: "5-hour", usedPercent: 9, resetsAt: now.addingTimeInterval(3 * 3600)),
                UsageMeter(label: "Weekly", usedPercent: 56, resetsAt: now.addingTimeInterval(2 * 86400)),
                UsageMeter(label: "Lark weekly", usedPercent: 92, resetsAt: now.addingTimeInterval(2 * 86400)),
            ], canFetch: true, readAt: now.addingTimeInterval(-60)),
            UsageReport(source: .cursor, plan: "Pro plan", canFetch: true, offersFetch: true),
            UsageReport(source: .grok, plan: "Grok Bot Plan", meters: [
                UsageMeter(label: "Weekly", usedPercent: 0.4, resetsAt: now.addingTimeInterval(6 * 86400)),
            ], readAt: now.addingTimeInterval(-7200)),
            UsageReport(source: .antigravity, plan: "Fixture Pro plan", meters: [
                UsageMeter(label: "Lark Models 5-hour", usedPercent: 98.3, resetsAt: now.addingTimeInterval(2 * 3600)),
                UsageMeter(label: "Lark Models weekly", usedPercent: 26, resetsAt: now.addingTimeInterval(6 * 86400)),
            ], credits: "0 AI credits", canFetch: true, readAt: now),
        ]
    }

    @objc private func showSettings() {
        overlay?.close()
        preferences.refreshSystemState()
        let window: NSWindow
        if let preferencesWindow {
            window = preferencesWindow
        } else {
            let size = PreferencesView.windowSize
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
            window.title = "Side Eye Settings"
            window.contentMinSize = NSSize(width: 470, height: 410)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: PreferencesView(model: preferences, store: store))
            window.setContentSize(size)
            window.center()
            if !fixtureMode { window.setFrameAutosaveName("Side Eye Settings") }
            preferencesWindow = window
        }
        takeFront()
        window.orderFrontRegardless()
        window.makeKey()
    }

    /// Shows the welcome window to someone who has never run Side Eye, at every launch until they close
    /// it. From their first launch Side Eye also opens at login; the window's checkbox shows that and
    /// undoes it.
    private func showWelcomeOnFirstRun() {
        let launch = FirstLaunch.begin(in: defaults)
        if launch.isNewUser { preferences.openAtLoginForNewUser() }
        if launch.showsWelcome { showWelcome() }
    }

    @objc private func showWelcome() {
        preferences.refreshSystemState()
        if welcomeWindow == nil {
            var size = WelcomeView.windowSize(offersSummaries: preferences.hasSummaryServer,
                                                  offersAntigravityChats: preferences.offersAntigravityChats)
            // On a short screen the window stays on it and its content scrolls.
            if let visible = NSScreen.main?.visibleFrame.height { size.height = min(size.height, visible - 60) }
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false)
            window.title = "Welcome to Side Eye"
            window.isReleasedWhenClosed = false
            // No opening animation: it does not run while the display is asleep, which is when a login
            // item starts.
            window.animationBehavior = .none
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.welcomeClosed() }
            }
            window.contentViewController = NSHostingController(rootView: WelcomeView(
                model: preferences, store: store,
                showSideEye: { [weak self] in self?.overlay?.show(keyboard: true) },
                done: { [weak self] in self?.welcomeWindow?.close() }))
            window.setContentSize(size)
            window.center()
            welcomeWindow = window
        }
        takeFront()
        welcomeWindow?.orderFrontRegardless()
        welcomeWindow?.makeKey()
    }

    /// Makes Side Eye the active app before it shows a window. Side Eye has no Dock icon and is often
    /// started by a script, and then `activate()` alone is refused: the window opens behind whatever
    /// the person is looking at, or in front but drawn as inactive, with its switches washed out.
    private func takeFront() {
        (NSApp as FrontTaking).activate(ignoringOtherApps: true)
    }

    /// Closing the welcome window, with its button or the red one, is what counts as having seen it.
    private func welcomeClosed() {
        if !fixtureMode { FirstLaunch.welcomeClosed(in: defaults) }
    }

    private func performPreferenceAction(_ action: PreferencesModel.Action) {
        switch action {
        case .moveOverlay: overlay?.moveToPointerDisplay()
        case .restoreArchived: store.restoreHidden()
        case .refreshSources: scanner?.refresh()
        }
    }

    private func loadSettingsFixture() {
        let now = Date()
        store.ingest([
            Session(id: "fixture:main", source: .grok, title: "Fixture main", status: .idle, updatedAt: now,
                    route: .url("https://example.com")),
            Session(id: "fixture:side", source: .grok, title: "Fixture side", status: .idle, updatedAt: now,
                    route: .url("https://example.com")),
            Session(id: "fixture:codex", source: .codex, title: "Fixture Codex", status: .idle, updatedAt: now,
                    route: .url("https://example.com")),
        ])
        // SIDE_EYE_PREVIEW_PANE=general draws General in place of Apps.
        let general = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_PANE"] == "general"
        preferences.selection = general ? .general : .sources
        // In memory only: the fixture never reads a token or sends a request.
        for source in UsageFetch.sources { preferences.setUsageFetch(source, enabled: source == .claude) }
        showSettings()
        // With a preview folder, a picture of the Apps pane once it has drawn.
        guard let folder = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_DIRECTORY"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let view = self?.preferencesWindow?.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent(general ? "settings-general.png" : "settings-apps.png"))
        }
    }

    /// The sidebar grows into the cockpit: one or the other is on screen, never both.
    private func showCockpit(selecting id: String?) {
        overlay?.close()
        overlay?.clearAttentionNudge()
        cockpit?.show(selecting: id)
    }

    private func useShortcut(_ shortcut: Shortcut) {
        if let cockpit, cockpit.isShowing {
            switch shortcut {
            case .overlay, .cockpit: cockpit.close(); return
            case .archive: cockpit.archiveSelection(); return
            case .next, .board: break
            case .palette, .details, .jumpNumber: cockpit.close()
            default: cockpit.openRow(shortcut.rawValue); return
            }
        }
        switch shortcut {
        case .cockpit:
            showCockpit(selecting: overlay?.isShowing == true ? store.selectedID : nil)
        case .board: openBoard()
        case .overlay: overlay?.toggleKeyboard()
        case .next:
            if store.numberEntry != nil { overlay?.openEnteredNumber() }
            else { jumpToNext() }
        case .jumpNumber:
            overlay?.jumpByNumber()
        case .details:
            overlay?.toggleDetails()
        case .palette:
            overlay?.openPalette()
        case .archive:
            if overlay?.isShowing == true, store.filter == .archive { return }
            if overlay?.isShowing == true, store.filter == .favorites {
                overlay?.report(OverlayController.favoritesKeepNotice)
                return
            }
            if let session = store.removeTarget(allowSelection: overlay?.isShowing ?? false) {
                hide(session)
            } else {
                overlay?.report("Open Side Eye and select a chat to archive")
            }
        default:
            overlay?.useNumberShortcut(shortcut.rawValue)
        }
    }

    private func open(_ requested: Session) {
        guard let session = store.session(id: requested.id) else { return }
        overlay?.close()
        cockpit?.close()
        overlay?.clearAttentionNudge()
        if RouteOpener.open(session.route) {
            store.acknowledge(session)
            // Without Accessibility, Antigravity only comes to the front: say why it shows another chat.
            if case .antigravity = session.route, !AntigravityJump.isAllowed {
                overlay?.report("Allow Accessibility in Side Eye’s Settings to open the exact Antigravity chat")
            }
        } else {
            overlay?.report("Couldn’t open this \(session.source.name) chat")
        }
    }

    private func hide(_ session: Session) {
        store.hide(session)
        overlay?.clearAttentionNudge()
        overlay?.report("Archived “\(session.title)”", undoable: true)
    }

    private func toggleLater(_ session: Session) {
        guard let deferred = store.toggleLater(session) else { return }
        overlay?.report(deferred ? "Moved “\(session.title)” to Later" : "Moved “\(session.title)” back to the Inbox",
                        undoable: true)
    }

    /// Several marked chats at once, as one step that Undo takes back.
    private func hide(_ sessions: [Session]) {
        store.hide(sessions)
        overlay?.clearAttentionNudge()
        overlay?.report("Archived \(sessions.count) chats", undoable: true)
    }

    private func toggleLater(_ sessions: [Session]) {
        guard let deferred = store.toggleLater(sessions) else { return }
        overlay?.report(deferred ? "Moved \(sessions.count) chats to Later"
                                 : "Moved \(sessions.count) chats back to the Inbox", undoable: true)
    }

    private func restoreArchived(_ session: Session) {
        if store.restoreArchived(session) { overlay?.report("Restored “\(session.title)” to the Inbox") }
    }

    private func archiveRead() {
        let count = store.archiveRead()
        overlay?.report(count == 0 ? "No read chats to archive"
                                   : "Archived \(count) read \(count == 1 ? "chat" : "chats")", undoable: count > 0)
    }

    /// Check for Updates, from either menu: asks GitHub now and says what it found. A newer release also
    /// shows as the note at the top of the sidebar, with its Update button.
    @objc private func checkForUpdates() {
        overlay?.report("Checking for updates…")
        Task { [weak self] in
            guard let self else { return }
            let result = await preferences.checkForUpdatesNow()
            overlay?.report(result.message)
        }
    }

    @objc private func showSessions() { overlay?.show(keyboard: true) }
    @objc private func openCockpit() { showCockpit(selecting: nil) }
    @objc private func openBoard() {
        overlay?.close()
        cockpit?.close()
        board?.show()
    }

    private func watch(_ who: String, _ on: Bool) {
        if on { watchers.insert(who) } else { watchers.remove(who) }
        scanner?.setWatching(!watchers.isEmpty)
    }
    @objc private func showArchive() { overlay?.showArchive() }
    @objc private func showUsage() { overlay?.showUsage() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func jumpToNext() {
        if let next = store.nextAttention() { open(next) }
        else { overlay?.report("You’re caught up") }
    }

    @objc private func undoHide() {
        overlay?.report(store.undoHide() ? "Last move undone" : "Nothing to undo")
    }

    @objc private func addSessionLink() {
        let alert = makeAlert("Add a chat link",
                              "Use a chat’s share or deep link to give it a shortcut in Side Eye.")
        let title = NSTextField(string: "")
        title.placeholderString = "Chat name"
        let link = NSTextField(string: "")
        link.placeholderString = "Chat URL"
        let sources = NSPopUpButton()
        sources.addItems(withTitles: Source.allCases.map(\.name))
        let stack = NSStackView(views: [title, link, sources])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        title.widthAnchor.constraint(equalToConstant: 286).isActive = true
        link.widthAnchor.constraint(equalTo: title.widthAnchor).isActive = true
        stack.frame = CGRect(origin: .zero, size: stack.fittingSize)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Add chat")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = title
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let label = title.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = link.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let supported = ["https", "codex", "claude", "cursor", "grok", "grokbot"]
        guard !label.isEmpty, let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              supported.contains(scheme), (scheme != "https" || url.host != nil),
              Source.allCases.indices.contains(sources.indexOfSelectedItem) else {
            overlay?.report("Enter a chat name and a valid URL")
            return
        }
        let source = Source.allCases[sources.indexOfSelectedItem]
        defaults.set(true, forKey: source.enabledKey)
        store.addLink(title: String(label.prefix(120)), source: source, url: url)
        overlay?.show(keyboard: true)
    }

    private func makeAlert(_ title: String, _ message: String) -> NSAlert {
        overlay?.close()
        takeFront()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        return alert
    }

    /// An accessory app shows no menu bar at the top of the screen, yet AppKit still routes ⌘V, ⌘A, ⌘W
    /// and ⌘Q in windows and alerts through `NSApp.mainMenu`.
    static func mainMenu(target: AnyObject?, settings: Selector, quit: Selector, board: Selector? = nil) -> NSMenu {
        let bar = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Side Eye")
        if let board {
            let boardItem = NSMenuItem(title: "Open Board", action: board, keyEquivalent: "b")
            boardItem.target = target
            appMenu.addItem(boardItem)
        }
        let settingsItem = NSMenuItem(title: "Settings", action: settings, keyEquivalent: ",")
        settingsItem.target = target
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Side Eye", action: quit, keyEquivalent: "q")
        quitItem.target = target
        appMenu.addItem(quitItem)
        appItem.submenu = appMenu
        bar.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        bar.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        let fullScreen = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.control, .command]
        windowMenu.addItem(fullScreen)
        windowItem.submenu = windowMenu
        bar.addItem(windowItem)

        return bar
    }
}
