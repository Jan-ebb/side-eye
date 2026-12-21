import AppKit
import Combine
import SwiftUI

/// How the cockpit groups its chats. G cycles through them, and the choice is kept.
enum CockpitGrouping: String, CaseIterable {
    case project, status, app

    var label: String {
        switch self {
        case .project: "Project"
        case .status: "Status"
        case .app: "App"
        }
    }
}

struct CockpitSection: Identifiable, Equatable {
    let id: String
    let title: String
    /// A group of chats whose app reports no folder: its title is the app's name.
    var isFallback = false
    /// What its chats ask of you, in words, such as "1 needs you · 2 working".
    let counts: String
    /// The most pressing state among its chats, which its header glyph shows.
    let lead: SessionGroup
    let rows: [SessionRow]
}

/// The cockpit's own state. The chats themselves stay in `SessionStore`, so the cockpit, the sidebar
/// and the pill always agree.
@MainActor
final class CockpitModel: ObservableObject {
    static let groupingKey = "cockpitGrouping"

    @Published var selectedID: String? {
        didSet { if selectedID != oldValue { detailPage = 0 } }
    }
    @Published private(set) var grouping: CockpitGrouping
    /// Nil until / starts a search.
    @Published var query: String? {
        didSet { if oldValue != query { onSearch?(query) } }
    }
    var onSearch: ((String?) -> Void)?
    /// The latest request, reply and pending action of each chat, read in the background.
    @Published private(set) var evidence: [String: (key: String, value: SessionEvidence)] = [:]
    /// Which part of the detail pane Space has scrolled to.
    @Published var detailPage = 0

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        // "repo", the grouping by folder that came before projects, becomes Project too.
        grouping = defaults?.string(forKey: Self.groupingKey).flatMap(CockpitGrouping.init) ?? .project
    }

    func cycleGrouping(backward: Bool = false) {
        let all = CockpitGrouping.allCases
        let index = all.firstIndex(of: grouping) ?? 0
        setGrouping(all[(index + (backward ? all.count - 1 : 1)) % all.count])
    }

    func setGrouping(_ value: CockpitGrouping) {
        guard grouping != value else { return }
        grouping = value
        defaults?.set(value.rawValue, forKey: Self.groupingKey)
    }

    func store(_ value: SessionEvidence, key: String, for id: String) {
        evidence[id] = (key, value)
    }

    func hasEvidence(_ session: Session) -> Bool {
        evidence[session.id]?.key == Self.evidenceKey(session)
    }

    func prune(keeping ids: Set<String>) {
        evidence = evidence.filter { ids.contains($0.key) }
    }

    /// Changes whenever the chat has something new to read.
    static func evidenceKey(_ session: Session) -> String {
        [session.id, session.activityID ?? String(session.updatedAt.timeIntervalSince1970),
         session.status.rawValue, session.stateSummary ?? ""].joined(separator: "|")
    }

    // Keep history separate from project assignment and the current chats sent for briefs.
    func sections(in store: SessionStore, projects: ProjectSorter) -> [CockpitSection] {
        let rows = store.cockpitRows
        let assigned = ProjectSorter.assign(rows.map(\.session), memory: projects.memory)
        var sections = Self.sections(rows, grouping: grouping, query: query,
                                     workingStart: store.workingStart, project: { assigned[$0.id] })
        let history = store.historyMatches(in: .cockpit)
        if !history.isEmpty {
            sections.append(CockpitSection(id: "history", title: "History", counts: String(history.count),
                                           lead: .quiet, rows: history))
        }
        return sections
    }

    // MARK: Grouping

    /// How pressing a chat is: what needs you first, then unread replies, then work in progress.
    static func rank(_ row: SessionRow) -> Int {
        switch row.session.status {
        case .needsInput: 0
        case .ready: row.needsReview ? 1 : 3
        case .working: 2
        case .idle, .unknown: 4
        }
    }

    /// `project` names the project a chat is in, or nil when nothing is known yet: see `ProjectSorter`.
    static func sections(_ rows: [SessionRow], grouping: CockpitGrouping, query: String?,
                         workingStart: (String) -> Date? = { _ in nil },
                         project: (Session) -> String? = { $0.workspace },
                         extraText: (SessionRow) -> String = { _ in "" }) -> [CockpitSection] {
        let terms = (query ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        let visible = terms.isEmpty ? rows : rows.filter { row in
            let session = row.session
            let text = [session.title, session.source.name, session.detail, session.stateSummary ?? "",
                        row.statusLabel, project(session) ?? "", session.repository ?? "", extraText(row)]
                .joined(separator: " ").lowercased()
            return terms.allSatisfy { text.contains($0) }
        }
        // Working chats keep the time their turn began, so they hold still while they report activity.
        func date(_ row: SessionRow) -> Date {
            switch row.session.status {
            case .working: workingStart(row.id) ?? row.session.updatedAt
            case .ready: row.session.completedAt ?? row.session.updatedAt
            default: max(row.session.updatedAt, row.session.completedAt ?? .distantPast)
            }
        }
        func ordered(_ members: [SessionRow]) -> [SessionRow] {
            members.sorted { lhs, rhs in
                let first = rank(lhs), second = rank(rhs)
                if first != second { return first < second }
                let a = date(lhs), b = date(rhs)
                return a != b ? a > b : lhs.id < rhs.id
            }
        }

        struct Bucket { var title: String; var isFallback: Bool; var order: Int; var rows: [SessionRow] }
        var buckets: [String: Bucket] = [:]
        for row in visible {
            let session = row.session
            let id: String, title: String, order: Int
            var isFallback = false
            switch grouping {
            case .project:
                if let name = project(session) {
                    id = "project:" + ProjectSorter.key(name)
                    title = name
                } else {
                    id = "app:" + session.source.rawValue
                    title = session.source.name
                    isFallback = true
                }
                order = 0
            case .status:
                let group = SessionGroup(row)
                id = "status:\(group.rawValue)"
                title = group.label
                order = group.rawValue
            case .app:
                id = "app:" + session.source.rawValue
                title = session.source.name
                order = Source.allCases.firstIndex(of: session.source) ?? 0
            }
            buckets[id, default: Bucket(title: title, isFallback: isFallback, order: order, rows: [])].rows.append(row)
        }

        let sections = buckets.map { id, bucket -> (CockpitSection, rank: Int, latest: Date, order: Int) in
            let rows = ordered(bucket.rows)
            let lead = rows.map(rank).min() ?? 4
            let latest = rows.map(date).max() ?? .distantPast
            let section = CockpitSection(id: id, title: bucket.title, isFallback: bucket.isFallback,
                                         counts: counts(rows, grouping: grouping),
                                         lead: rows.first.map(SessionGroup.init) ?? .quiet, rows: rows)
            return (section, lead, latest, bucket.order)
        }
        return sections.sorted { lhs, rhs in
            if grouping != .project, lhs.order != rhs.order { return lhs.order < rhs.order }
            // Projects with something that needs you rise to the top; then the one active most recently.
            // Chats not in a project yet, grouped by app, come after every project at the same level.
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.0.isFallback != rhs.0.isFallback { return !lhs.0.isFallback }
            if lhs.latest != rhs.latest { return lhs.latest > rhs.latest }
            return lhs.0.id < rhs.0.id
        }.map(\.0)
    }

    private static func counts(_ rows: [SessionRow], grouping: CockpitGrouping) -> String {
        if grouping == .status { return "\(rows.count)" }
        let needs = rows.filter { $0.session.status == .needsInput }.count
        let review = rows.filter { $0.session.status == .ready && $0.needsReview }.count
        let working = rows.filter { $0.session.status == .working }.count
        var parts: [String] = []
        if needs > 0 { parts.append("\(needs) needs you") }
        if review > 0 { parts.append("\(review) to review") }
        if working > 0 { parts.append("\(working) working") }
        let rest = rows.count - needs - review - working
        if rest > 0 { parts.append(parts.isEmpty ? "\(rest) quiet" : "\(rest) more") }
        return parts.joined(separator: " · ")
    }
}

@MainActor
private final class CockpitPanel: NSPanel {
    var handleKey: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Side Eye cockpit"
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        hasShadow = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, handleKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

/// The cockpit: every current chat on half the screen, grouped by project, with the selected chat's latest
/// request, reply and pending action beside the list. It is built once and only shown and hidden, so it
/// appears at once, and everything in it works from the keyboard.
@MainActor
final class CockpitController {
    private let store: SessionStore
    let model: CockpitModel
    let projects: ProjectSorter
    let briefs: CodexBriefs
    private let panel = CockpitPanel()
    private let loader: EvidenceLoader
    private let defaults: UserDefaults?
    private var rowsWatch: AnyCancellable?
    private var sortWatch: AnyCancellable?
    private var briefWatch: AnyCancellable?
    private var clickMonitor: Any?
    private var resignToken: NSObjectProtocol?
    /// Where the selection was, so archiving a chat selects the one that takes its place.
    private var selectedIndex = 0

    var onOpen: ((Session) -> Void)?
    var onHide: ((Session) -> Void)?
    var onLater: ((Session) -> Void)?
    var onTogglePin: ((Session) -> Void)?
    var onUndo: (() -> Void)?
    var onShowSettings: (() -> Void)?
    /// C: back to the sidebar, with this chat selected.
    var onCollapse: ((String?) -> Void)?
    /// B: the board, a window to keep open.
    var onBoard: (() -> Void)?
    var onWatching: ((Bool) -> Void)?
    /// False while the scripted checks run, so a real click or app switch cannot close the cockpit mid-check.
    var closesWhenLeft = true

    var isShowing: Bool { panel.isVisible }

    /// Set once the cockpit has been opened: from then on new chats are sorted into projects as they
    /// turn up, so it opens already grouped.
    static let usedKey = "cockpitOpened"

    init(store: SessionStore, defaults: UserDefaults? = .standard, projects: ProjectSorter? = nil,
         briefs: CodexBriefs? = nil) {
        self.store = store
        self.defaults = defaults
        model = CockpitModel(defaults: defaults)
        model.onSearch = { [weak store] in store?.searchHistory($0, in: .cockpit) }
        loader = EvidenceLoader(model: model, defaults: defaults)
        self.projects = projects ?? ProjectSorter.live(defaults: defaults)
        self.briefs = briefs ?? CodexBriefs(defaults: defaults)
        let view = CockpitView(store: store, model: model, projects: self.projects, briefs: self.briefs,
                               select: { [weak self] in self?.select($0) },
                               open: { [weak self] in self?.open($0) },
                               setGrouping: { [weak self] in self?.model.setGrouping($0) })
        let host = NSHostingView(rootView: view)
        // The cockpit takes the size show() gives it. Left to SwiftUI, a row of key hints wider than half
        // the screen grew the window past the screen's edge.
        host.sizingOptions = []
        host.wantsLayer = true
        panel.contentView = host
        panel.handleKey = { [weak self] in self?.handleKey($0) ?? false }
        // A second after the chats change, any new one is sorted into its project.
        sortWatch = store.$rows.debounce(for: .seconds(1), scheduler: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShowing || self.defaults?.bool(forKey: Self.usedKey) == true else { return }
                self.sortProjects()
            }
        }
        // Briefs stay current while the cockpit is closed too: a chat that finishes or asks for you gets a
        // new one, so it is there the moment you look.
        briefWatch = store.$rows.debounce(for: .seconds(2), scheduler: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshBriefs() }
        }
        resignToken = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                             object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.closesWhenLeft, self.isShowing, !self.panel.isKeyWindow else { return }
                self.close()
            }
        }
    }

    var orderedRows: [SessionRow] { sections.flatMap(\.rows) }

    private var sections: [CockpitSection] {
        model.sections(in: store, projects: projects)
    }

    /// The groups as listed, for the checks.
    var sectionTitles: [String] { sections.map(\.title) }

    func sortProjects() {
        projects.sort(store.cockpitRows.map(\.session))
    }

    /// Asks Codex about chats with something new. With the cockpit open, chats with no brief yet too.
    func refreshBriefs() {
        // The board, when it is open, keeps its own selection first in line.
        if isShowing { briefs.focusID = model.selectedID }
        briefs.refresh(store.cockpitRows.map(\.session), all: isShowing)
    }

    private var selectedRow: SessionRow? {
        orderedRows.first { $0.id == model.selectedID }
    }

    func toggle(selecting id: String? = nil) {
        if isShowing { close() } else { show(selecting: id) }
    }

    func show(selecting id: String? = nil) {
        model.query = nil
        let rows = orderedRows
        let wanted = id ?? model.selectedID.flatMap { current in
            // Reopening keeps your place, unless something now needs you more.
            store.nextActionID == nil ? current : nil
        } ?? store.nextActionID
        model.selectedID = rows.contains { $0.id == wanted } ? wanted : rows.first?.id
        rememberIndex()

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let screen {
            let visible = screen.visibleFrame
            let inset: CGFloat = 8
            let width = max(720, (visible.width / 2).rounded()) - inset
            panel.setFrame(NSRect(x: visible.maxX - width - inset, y: visible.minY + inset,
                                  width: width, height: visible.height - 2 * inset), display: false)
        }
        panel.orderFrontRegardless()
        panel.makeKey()

        let historyReady = store.$historyResults.map { $0[.cockpit]?.rows != nil }.removeDuplicates().dropFirst()
        rowsWatch = store.$rows.dropFirst().map { _ in () }.merge(with: historyReady.map { _ in () })
            .sink { [weak self] in DispatchQueue.main.async { self?.rowsChanged() } }
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.closesWhenLeft, !self.panel.frame.contains(NSEvent.mouseLocation) else { return }
                    self.close()
                }
            }
        }
        onWatching?(true)
        requestEvidence(for: rows.map(\.session))
        defaults?.set(true, forKey: Self.usedKey)
        sortProjects()
        refreshBriefs()
    }

    func close() {
        guard isShowing else { return }
        panel.orderOut(nil)
        rowsWatch = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        loader.cancel()
        model.query = nil
        model.prune(keeping: Set(store.cockpitRows.map(\.id)))
        onWatching?(false)
    }

    /// ⌃⌥1–9 while the cockpit is open: its own rows.
    func openRow(_ position: Int) {
        let rows = orderedRows
        guard rows.indices.contains(position - 1) else { return }
        open(rows[position - 1].session)
    }

    /// ⌃⌥A while the cockpit is open.
    func archiveSelection() {
        if let row = selectedRow, !row.isHistorical { onHide?(row.session) }
    }

    // MARK: Selection

    private func select(_ id: String) {
        model.selectedID = id
        briefs.focusID = id
        rememberIndex()
        if let row = selectedRow, !row.isHistorical { requestEvidence(for: [row.session], first: true) }
    }

    private func open(_ session: Session) {
        onOpen?(session)
    }

    private func rememberIndex() {
        if let index = orderedRows.firstIndex(where: { $0.id == model.selectedID }) { selectedIndex = index }
    }

    private func move(by step: Int) {
        let rows = orderedRows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == model.selectedID }.map { max(0, min(rows.count - 1, $0 + step)) } ?? 0
        select(rows[index].id)
    }

    private func jumpSection(forward: Bool) {
        let sections = self.sections
        guard !sections.isEmpty else { return }
        let current = sections.firstIndex { $0.rows.contains { $0.id == model.selectedID } } ?? 0
        let target = max(0, min(sections.count - 1, current + (forward ? 1 : -1)))
        // Going back from inside a group first returns to its top, as ⌥↑ does in the sidebar.
        if !forward, sections[current].rows.first?.id != model.selectedID {
            if let first = sections[current].rows.first { select(first.id) }
            return
        }
        if let first = sections[target].rows.first { select(first.id) }
    }

    private func rowsChanged() {
        guard isShowing else { return }
        let rows = orderedRows
        if !rows.contains(where: { $0.id == model.selectedID }) {
            // A delayed first result starts at the top, regardless of the row selected before typing.
            let index = model.query == nil ? selectedIndex : 0
            model.selectedID = rows.isEmpty ? nil : rows[min(index, rows.count - 1)].id
        }
        rememberIndex()
        requestEvidence(for: rows.filter { !$0.isHistorical && !model.hasEvidence($0.session) }.map(\.session))
    }

    // MARK: Evidence

    private func requestEvidence(for sessions: [Session], first: Bool = false) {
        loader.request(sessions, first: first)
    }

    // MARK: Checks

    var frame: NSRect { panel.frame }

    /// Hands the cockpit a key as if it were typed, for the scripted checks.
    func sendTestKey(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = []) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: panel.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return }
        panel.sendEvent(event)
    }

    /// Draws the cockpit as it is on screen.
    func render(to url: URL) {
        guard let view = panel.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Shows the cockpit and draws it, and says how long that took.
    func showMeasured(selecting id: String? = nil) -> Duration {
        let clock = ContinuousClock()
        return clock.measure {
            show(selecting: id)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
        }
    }

    // MARK: Keys

    private static let typed = CharacterSet.alphanumerics
        .union(.punctuationCharacters).union(.symbols).union(CharacterSet(charactersIn: " "))

    private func handleKey(_ event: NSEvent) -> Bool {
        guard isShowing else { return false }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let code = event.keyCode
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == [.command] {
            switch key {
            case "q": return false
            case "z": onUndo?()
            case "w": close()
            case ",": close(); onShowSettings?()
            case "u":
                if let row = selectedRow, !row.isHistorical {
                    if row.needsReview { store.markRead(row.session) } else { store.markUnread(row.session) }
                }
            case "f": startSearch()
            default: break
            }
            return true
        }
        if flags == [.option], code == 125 || code == 126 {
            jumpSection(forward: code == 125)
            return true
        }
        if code == 125 || code == 126 {
            move(by: code == 125 ? 1 : -1)
            return true
        }

        if let query = model.query {
            switch code {
            case 53: model.query = nil; selectFirstMatchIfNeeded()
            case 36, 76: if let row = orderedRows.first(where: { $0.id == model.selectedID }) ?? orderedRows.first { open(row.session) }
            case 51, 117:
                if flags.contains(.option) { model.query = SessionStore.droppingLastWord(from: query) }
                else if query.isEmpty { model.query = nil }
                else { model.query = String(query.dropLast()) }
                selectFirstMatchIfNeeded()
            default:
                guard flags.subtracting([.shift, .option]).isEmpty, let text = event.characters, !text.isEmpty,
                      text.unicodeScalars.allSatisfy({ Self.typed.contains($0) }) else { return true }
                model.query = String((query + text).prefix(80))
                selectFirstMatchIfNeeded()
            }
            return true
        }

        guard flags.subtracting(.shift).isEmpty else { return false }
        let shift = flags.contains(.shift)
        switch code {
        case 53: close(); return true
        case 36, 76: if let row = selectedRow { open(row.session) }; return true
        case 51, 117: if !event.isARepeat { archiveSelection() }; return true
        case 48: model.cycleGrouping(backward: shift); keepSelectionVisible(); return true
        case 49: model.detailPage = max(0, model.detailPage + (shift ? -1 : 1)); return true
        default: break
        }
        switch key {
        case "j": move(by: 1)
        case "k": move(by: -1)
        case "g": model.cycleGrouping(backward: shift); keepSelectionVisible()
        case "/": startSearch()
        case "c": let id = model.selectedID; close(); onCollapse?(id)
        case "b": close(); onBoard?()
        case "o": if let row = selectedRow { open(row.session) }
        case "e": if !event.isARepeat { archiveSelection() }
        case "l": if !event.isARepeat, let row = selectedRow { onLater?(row.session) }
        case "f", "p": if !event.isARepeat, let row = selectedRow { onTogglePin?(row.session) }
        case "z": if !event.isARepeat { onUndo?() }
        case "r": if !event.isARepeat, let row = selectedRow { briefs.refreshNow(row.session) }
        default:
            if let position = Int(key), (1...9).contains(position) { openRow(position) }
        }
        return true
    }

    private func startSearch() {
        if model.query == nil { model.query = "" }
    }

    private func selectFirstMatchIfNeeded() {
        let rows = orderedRows
        if !rows.contains(where: { $0.id == model.selectedID }) { model.selectedID = rows.first?.id }
        rememberIndex()
    }

    private func keepSelectionVisible() {
        rememberIndex()
        if let id = model.selectedID, let session = store.session(id: id) { requestEvidence(for: [session], first: true) }
    }
}

/// Reads chats' latest request, reply and pending action one at a time off the main thread, the selected
/// one first, so the keys never wait. The cockpit and the board each keep one.
@MainActor
final class EvidenceLoader {
    private let model: CockpitModel
    private let defaults: UserDefaults?
    private let reader = SessionEvidenceReader()
    private var queue: [Session] = []
    private var worker: Task<Void, Never>?

    init(model: CockpitModel, defaults: UserDefaults?) {
        self.model = model
        self.defaults = defaults
    }

    func request(_ sessions: [Session], first: Bool = false) {
        let missing = sessions.filter { !model.hasEvidence($0) }
        guard !missing.isEmpty else { return }
        let ids = Set(missing.map(\.id))
        queue.removeAll { ids.contains($0.id) }
        if first { queue.insert(contentsOf: missing, at: 0) } else { queue.append(contentsOf: missing) }
        if let selected = model.selectedID, let index = queue.firstIndex(where: { $0.id == selected }), index > 0 {
            queue.insert(queue.remove(at: index), at: 0)
        }
        guard worker == nil else { return }
        let reader = self.reader
        worker = Task { [weak self] in
            while let self, !self.queue.isEmpty {
                let session = self.queue.removeFirst()
                guard !self.model.hasEvidence(session) else { continue }
                let includeTranscript = self.defaults?.bool(forKey: SessionSummaryProvider.preferenceKey) ?? false
                let evidence = await Task.detached(priority: .userInitiated) {
                    reader.read(session, includeTranscript: includeTranscript)
                }.value
                self.model.store(evidence, key: CockpitModel.evidenceKey(session), for: session.id)
            }
            self?.worker = nil
        }
    }

    func cancel() { queue.removeAll() }
}

// MARK: - View

struct CockpitView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var model: CockpitModel
    @ObservedObject var projects: ProjectSorter
    @ObservedObject var briefs: CodexBriefs
    let select: (String) -> Void
    let open: (Session) -> Void
    let setGrouping: (CockpitGrouping) -> Void

    @Environment(\.colorScheme) private var colorScheme
    private var colors: OverlayColors { OverlayColors(dark: colorScheme == .dark) }

    var body: some View {
        let sections = model.sections(in: store, projects: projects)
        let rows = sections.flatMap(\.rows)
        let selected = rows.first { $0.id == model.selectedID }
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                header(rows: rows)
                Rectangle().fill(colors.divider).frame(height: 1)
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        list(sections, now: context.date)
                            .frame(width: max(320, min(500, geometry.size.width * 0.44)))
                        Rectangle().fill(colors.divider).frame(width: 1)
                        detail(selected, now: context.date)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                Rectangle().fill(colors.divider).frame(height: 1)
                footer
            }
        }
        .background(colors.surface, in: RoundedRectangle(cornerRadius: OverlayMetrics.sidebarCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: OverlayMetrics.sidebarCornerRadius, style: .continuous)
                .strokeBorder(colors.divider)
        }
        .clipShape(RoundedRectangle(cornerRadius: OverlayMetrics.sidebarCornerRadius, style: .continuous))
    }

    // MARK: Header

    private func header(rows: [SessionRow]) -> some View {
        HStack(spacing: 12) {
            if let query = model.query {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(colors.secondary)
                    Text(query.isEmpty ? "Search all chats" : query)
                        .foregroundStyle(query.isEmpty ? colors.tertiary : colors.primary)
                    Rectangle().fill(colors.accent).frame(width: 1.5, height: 15)
                }
                .font(.system(size: 14))
                Spacer()
                Text(rows.count == 1 ? "1 chat" : "\(rows.count) chats")
                    .font(.system(size: 12)).foregroundStyle(colors.secondary)
                KeyCap(key: "esc", colors: colors)
            } else {
                Text("Cockpit")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.primary)
                HStack(spacing: 2) {
                    ForEach(CockpitGrouping.allCases, id: \.self) { grouping in
                        let on = grouping == model.grouping
                        Button { setGrouping(grouping) } label: {
                            Text(grouping.label)
                                .font(.system(size: 12, weight: on ? .semibold : .regular))
                                .foregroundStyle(on ? colors.primary : colors.secondary)
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(on ? colors.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    KeyCap(key: "G", colors: colors).padding(.leading, 4)
                }
                if model.grouping == .project, projects.isSorting {
                    Text("Sorting new chats…")
                        .font(.system(size: 11))
                        .foregroundStyle(colors.tertiary)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }
                Spacer()
                tally
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var tally: some View {
        let rows = store.cockpitRows
        let needs = rows.filter { $0.session.status == .needsInput }.count
        let review = rows.filter { $0.session.status == .ready && $0.needsReview }.count
        let working = rows.filter { $0.session.status == .working }.count
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                tallyItem(.needsInput, needs, "needs you")
                tallyItem(.finished, review, "to review")
                tallyItem(.working, working, "working")
            }
            HStack(spacing: 10) {
                tallyItem(.needsInput, needs, nil)
                tallyItem(.finished, review, nil)
                tallyItem(.working, working, nil)
            }
        }
    }

    private func tallyItem(_ group: SessionGroup, _ count: Int, _ label: String?) -> some View {
        HStack(spacing: 5) {
            GroupGlyph(group: group, colors: colors)
            Text(label.map { "\(count) \($0)" } ?? "\(count)")
                .font(.system(size: 12, weight: count > 0 ? .medium : .regular).monospacedDigit())
                .foregroundStyle(count > 0 ? GroupGlyph.tint(group, colors) : colors.tertiary)
        }
        .opacity(count > 0 ? 1 : 0.6)
    }

    // MARK: List

    private func list(_ sections: [CockpitSection], now: Date) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                if sections.isEmpty {
                    let empty = model.query == nil ? "No current chats." : "No chats match."
                    Text(store.searchingHistory(in: .cockpit) ? "Searching history…" : empty)
                        .font(.system(size: 13))
                        .foregroundStyle(colors.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    let starts = Self.starts(of: sections)
                    ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                        Section {
                            // Keyed by group and chat: LazyVStack reuses a row's drawing by its ID across
                            // sections, so a chat that changed group kept its old number and highlight.
                            ForEach(Self.items(section, start: starts[index])) { item in
                                let row = item.row
                                CockpitRow(row: row, position: item.position,
                                           selected: row.id == model.selectedID,
                                           // Under its project, a chat names its folder only when the
                                           // folder is called something else, like "api" under Acme.
                                           showsWorkspace: model.grouping != .project
                                               || ProjectSorter.key(row.session.workspace ?? "") != ProjectSorter.key(section.title),
                                           showsStatus: !row.isHistorical && model.grouping != .status,
                                           headline: briefs.brief(for: row.id)?.headline,
                                           colors: colors, now: now)
                                    .onTapGesture { select(row.id) }
                            }
                        } header: {
                            sectionHeader(section)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
                .listScrollEnds()
            }
            .onChange(of: model.selectedID) { old, new in
                guard let key = Self.selectedKey(sections, new) else { return }
                ListScroll.scroll(proxy, to: ListScroll.target(in: Self.keys(sections), to: key,
                                                               from: Self.selectedKey(sections, old)))
            }
            .onChange(of: model.grouping) { _, _ in
                revealSelection(sections, proxy)
            }
            .onAppear {
                revealSelection(sections, proxy)
            }
        }
    }

    private struct ListItem: Identifiable {
        let id: String
        let row: SessionRow
        let position: Int
    }

    private static func rowKey(_ section: CockpitSection, _ id: String) -> String { section.id + "/" + id }

    private static func items(_ section: CockpitSection, start: Int) -> [ListItem] {
        section.rows.enumerated().map { offset, row in
            ListItem(id: rowKey(section, row.id), row: row, position: start + offset + 1)
        }
    }

    private func revealSelection(_ sections: [CockpitSection], _ proxy: ScrollViewProxy) {
        guard let key = Self.selectedKey(sections, model.selectedID) else { return }
        ListScroll.scroll(proxy, to: ListScroll.reveal(in: Self.keys(sections), key, anchor: .center))
    }

    private static func keys(_ sections: [CockpitSection]) -> [String] {
        sections.flatMap { section in section.rows.map { rowKey(section, $0.id) } }
    }

    private static func selectedKey(_ sections: [CockpitSection], _ id: String?) -> String? {
        guard let id, let section = sections.first(where: { $0.rows.contains { $0.id == id } }) else { return nil }
        return rowKey(section, id)
    }

    private static func starts(of sections: [CockpitSection]) -> [Int] {
        var total = 0
        return sections.map { section in
            defer { total += section.rows.count }
            return total
        }
    }

    private func sectionHeader(_ section: CockpitSection) -> some View {
        HStack(spacing: 7) {
            GroupGlyph(group: section.lead, colors: colors)
            Text(section.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(section.isFallback ? colors.secondary : colors.primary)
                .lineLimit(1)
            if section.isFallback {
                Text("no project yet")
                    .font(.system(size: 11))
                    .foregroundStyle(colors.tertiary)
            }
            Spacer(minLength: 8)
            Text(section.counts)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(colors.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(colors.surface)
    }

    // MARK: Detail

    @ViewBuilder
    private func detail(_ row: SessionRow?, now: Date) -> some View {
        if let row {
            CockpitDetail(row: row, evidence: row.isHistorical ? nil : model.evidence[row.id]?.value,
                          loading: !row.isHistorical && !model.hasEvidence(row.session),
                          transcriptsOn: UserDefaults.standard.bool(forKey: SessionSummaryProvider.preferenceKey),
                          brief: row.isHistorical ? .off : briefState(row.session),
                          isFavorite: store.isPinned(row.id), page: model.detailPage,
                          colors: colors, now: now, open: { open(row.session) })
                .id(row.id)
        } else {
            Text("Select a chat to see where it stands.")
                .font(.system(size: 13))
                .foregroundStyle(colors.secondary)
        }
    }

    private func briefState(_ session: Session) -> BriefState {
        guard briefs.isEnabled else { return .off }
        let brief = briefs.brief(for: session.id)
        let updating = briefs.updating.contains(session.id)
        if let brief { return .shown(brief, current: briefs.isCurrent(session), updating: updating) }
        if updating { return .writing }
        if let problem = briefs.problem { return .problem(problem) }
        return .waiting
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 14) {
            if let notice = store.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.primary)
                    .lineLimit(1)
                if store.noticeOffersUndo { hint("Z", "Undo") }
                Spacer()
            } else if model.query != nil {
                hint("↑↓", "Move"); hint("↵", "Open"); hint("esc", "Clear")
                Spacer()
            } else {
                // Every hint when they fit; on a narrower screen the keys you need least drop out first.
                ViewThatFits(in: .horizontal) {
                    hints(full: true)
                    hints(full: false)
                    HStack(spacing: 14) { hint("↵", "Open"); hint("E", "Archive"); Spacer(minLength: 0); hint("esc", "Close") }
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
    }

    private func hints(full: Bool) -> some View {
        HStack(spacing: 14) {
            hint("↑↓", "Move")
            if full { hint("⌥↑↓", "Group") }
            hint("↵", "Open"); hint("E", "Archive"); hint("L", "Later"); hint("F", "Favorite")
            hint("/", "Search")
            if full && briefs.isEnabled { hint("R", "Rebrief") }
            if full { hint("Space", "Scroll") }
            Spacer(minLength: 8)
            if full { hint("B", "Board") }
            hint("C", "Sidebar"); hint("esc", "Close")
        }
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            KeyCap(key: key, colors: colors)
            Text(label).font(.system(size: 11)).foregroundStyle(colors.secondary)
        }
        .fixedSize()
    }
}

private struct CockpitRow: View {
    let row: SessionRow
    let position: Int
    let selected: Bool
    let showsWorkspace: Bool
    let showsStatus: Bool
    /// The Codex brief's one line, which says more than the local summary when there is one.
    var headline: String? = nil
    let colors: OverlayColors
    let now: Date

    var body: some View {
        let session = row.session
        let quiet = CockpitModel.rank(row) >= 3
        HStack(alignment: .top, spacing: 8) {
            Text(position <= 9 ? String(position) : "")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(selected ? colors.primary : colors.tertiary)
                .frame(width: 14, alignment: .trailing)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    SourceAppIcon(source: session.source, size: OverlayMetrics.sourceIconSize)
                    Text(session.title)
                        .font(.system(size: 13, weight: row.needsReview ? .semibold : .regular))
                        .foregroundStyle(row.needsReview || selected ? colors.primary : colors.body)
                        .lineLimit(1)
                    if row.needsReview {
                        Circle().fill(colors.accent).frame(width: 6, height: 6)
                    }
                    Spacer(minLength: 6)
                    if showsStatus {
                        Text(row.stateTitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(row.visualState.tint(colors))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    if let timestamp = row.timestamp {
                        RowTimestamp(date: timestamp, now: now, colors: colors)
                            .frame(minWidth: 26, alignment: .trailing)
                    }
                }
                if let line = secondLine {
                    Text(line)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, OverlayMetrics.sourceIconSize + 6)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .opacity(quiet && !selected ? 0.72 : 1)
        .background(selected ? colors.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var secondLine: String? {
        let place = showsWorkspace ? row.session.workspace : nil
        // A headline that only repeats the title says nothing the row doesn't already.
        let fresh = headline.flatMap { ProjectSorter.key($0) == ProjectSorter.key(row.session.title) ? nil : $0 }
        let summary = fresh ?? row.session.stateSummary
        switch (place, summary) {
        case let (place?, summary?): return "\(place) · \(summary)"
        case let (place?, nil): return place
        case let (nil, summary?): return summary
        default: return nil
        }
    }
}

struct CockpitDetail: View {
    let row: SessionRow
    let evidence: SessionEvidence?
    let loading: Bool
    let transcriptsOn: Bool
    let brief: BriefState
    let isFavorite: Bool
    let page: Int
    let colors: OverlayColors
    let now: Date
    let open: () -> Void

    private var session: Session { row.session }

    private struct Block: Identifiable {
        let id: String
        let label: String
        let text: String
        var tint: Color? = nil
    }

    private var blocks: [Block] {
        var blocks: [Block] = []
        if let action = evidence?.pendingAction {
            blocks.append(Block(id: "action", label: "Waiting on you", text: action, tint: colors.input))
        }
        if let request = evidence?.latestRequest {
            blocks.append(Block(id: "request", label: "You asked", text: request))
        }
        if let context = evidence?.activityContext {
            blocks.append(Block(id: "progress", label: session.status == .working ? "In progress" : "Latest activity",
                                text: Self.withoutLead(context)))
        }
        if let outcome = evidence?.latestOutcome {
            blocks.append(Block(id: "outcome", label: "Latest reply", text: outcome))
        }
        return blocks
    }

    /// The evidence readers phrase progress for the summary model ("Claude’s latest in-progress message: …").
    private static func withoutLead(_ text: String) -> String {
        guard let range = text.range(of: #"^[^:]{0,40}latest (in-progress |progress )?message: "#,
                                     options: .regularExpression) else { return text }
        return String(text[range.upperBound...])
    }

    var body: some View {
        let blocks = self.blocks
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    top.id("top")
                    ForEach(blocks) { block in
                        section(block).id(block.id)
                    }
                    if blocks.isEmpty {
                        Text(emptyText)
                            .font(.system(size: 12))
                            .foregroundStyle(colors.tertiary)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .onChange(of: page) { _, page in
                let anchors = ["top"] + blocks.map(\.id)
                proxy.scrollTo(anchors[min(page, anchors.count - 1)], anchor: .top)
            }
        }
    }

    private var emptyText: String {
        if row.isHistorical { return "Open this chat in \(session.source.name) to read the conversation." }
        if loading { return "Reading the chat…" }
        if !transcriptsOn { return "Turn on summaries in Settings → General to see the latest request and reply here." }
        return "Nothing more to show for this chat yet."
    }

    private var top: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SourceAppIcon(source: session.source, size: 14)
                Text([session.source.name, session.detail.isEmpty ? nil : session.detail]
                        .compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.system(size: 12))
                    .foregroundStyle(colors.secondary)
                    .lineLimit(1)
                if isFavorite {
                    Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(colors.secondary)
                }
            }
            Text(session.title)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(colors.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(row.stateTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(row.visualState.tint(colors))
                if let description = row.timestampDescription {
                    Text(description).font(.system(size: 12)).foregroundStyle(colors.secondary)
                }
                Spacer()
                Button(action: open) {
                    HStack(spacing: 6) {
                        Text("Open").font(.system(size: 12, weight: .medium))
                        KeyCap(key: "↵", colors: colors)
                    }
                    .foregroundStyle(colors.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(colors.inset, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(colors.divider) }
                }
                .buttonStyle(.plain)
            }
            if case .shown = brief {
                BriefCard(state: brief, colors: colors, now: now).padding(.top, 6)
            } else if let summary = session.stateSummary {
                Text(summary)
                    .font(.system(size: 14))
                    .foregroundStyle(colors.body)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            if case .shown = brief {} else if brief != .off {
                BriefCard(state: brief, colors: colors, now: now).padding(.top, 6)
            }
        }
    }

    private func section(_ block: Block) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(block.label.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(block.tint ?? colors.secondary)
            Text(block.text)
                .font(.system(size: 13))
                .foregroundStyle(colors.body)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(colors.inset, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Where a chat's Codex brief stands, for the cockpit's detail pane.
enum BriefState: Equatable {
    /// Codex briefs are switched off.
    case off
    /// On, and the chat is in line for one.
    case waiting
    case writing
    case problem(String)
    /// `current` is false while the brief speaks of an earlier turn.
    case shown(ChatBrief, current: Bool, updating: Bool)
}

/// The brief at the top of the detail pane: what the chat is, what is happening and what it means.
private struct BriefCard: View {
    let state: BriefState
    let colors: OverlayColors
    let now: Date

    var body: some View {
        switch state {
        case .off:
            EmptyView()
        case .waiting, .writing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                Text(state == .writing ? "Codex is writing a brief of this chat…" : "This chat is in line for a Codex brief.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.secondary)
            }
        case .problem(let reason):
            Text("No Codex brief yet: \(reason)")
                .font(.system(size: 12))
                .foregroundStyle(colors.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case let .shown(brief, current, updating):
            VStack(alignment: .leading, spacing: 12) {
                line("The story", brief.story, emphasis: true)
                if let update = BoardCardCopy.detail(brief.now, beyond: brief.story) {
                    line("Right now", update)
                }
                line("So what", brief.soWhat, tint: colors.accent)
                HStack(spacing: 6) {
                    if updating {
                        ProgressView().controlSize(.small).scaleEffect(0.55).frame(width: 12, height: 12)
                        Text("Codex is updating this brief…")
                    } else {
                        Text((current ? "Codex brief" : "Codex brief of an earlier turn") + ", "
                             + Self.age(brief.updated, now: now))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(colors.tertiary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.inset, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(colors.divider) }
            .opacity(current || updating ? 1 : 0.85)
        }
    }

    private func line(_ label: String, _ text: String, emphasis: Bool = false, tint: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(tint ?? colors.secondary)
                .frame(width: 74, alignment: .leading)
            Text(text)
                .font(.system(size: emphasis ? 14 : 13, weight: tint == nil ? .regular : .medium))
                .foregroundStyle(tint == nil ? colors.body : colors.primary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func age(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) h ago" }
        return "\(Int(seconds / 86_400)) d ago"
    }
}
