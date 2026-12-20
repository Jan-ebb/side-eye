import AppKit
import Combine
import SwiftUI

/// The board's columns, in the order a turn runs through them: an agent works, then asks you something or
/// finishes with a reply to review, then goes quiet.
enum BoardColumn: Int, CaseIterable, Identifiable {
    case working, needsYou, review, idle

    var id: Int { rawValue }

    init(_ group: SessionGroup) {
        switch group {
        case .working: self = .working
        case .needsInput: self = .needsYou
        case .finished: self = .review
        case .quiet: self = .idle
        }
    }

    var group: SessionGroup {
        switch self {
        case .working: .working
        case .needsYou: .needsInput
        case .review: .finished
        case .idle: .quiet
        }
    }

    var title: String { group.label }

    var emptyText: String {
        switch self {
        case .working: "No agent is working."
        case .needsYou: "Nothing is waiting on you."
        case .review: "No replies to review."
        case .idle: "No quiet chats."
        }
    }

    var goAction: BoardAction {
        switch self {
        case .working: .goWorking
        case .needsYou: .goNeedsYou
        case .review: .goReview
        case .idle: .goIdle
        }
    }

    var toggleAction: BoardAction {
        switch self {
        case .working: .toggleWorking
        case .needsYou: .toggleNeedsYou
        case .review: .toggleReview
        case .idle: .toggleIdle
        }
    }
}

struct BoardLane: Identifiable, Equatable {
    let column: BoardColumn
    let rows: [SessionRow]
    var id: Int { column.rawValue }
}

/// What the board shows besides the chats: the selection, the filter, the palette and the sheets. The
/// chat in focus and what was read about it stay in a `CockpitModel`, so the detail pane is the cockpit's.
@MainActor
final class BoardModel: ObservableObject {
    static let peekKey = "boardPeek"
    static let hiddenKey = "boardHiddenColumns"

    /// Chats picked with X, ⇧↑↓, ⌘A or ⌘-click; the chat actions act on all of them.
    @Published var marked: Set<String> = []
    /// Nil until / starts a filter.
    @Published var filter: String?
    /// Whether keys type into the filter.
    @Published var typing = false
    @Published var palette: BoardPalette? {
        didSet { if oldValue?.query != palette?.query { onSearch?(palette?.query) } }
    }
    var onSearch: ((String?) -> Void)?
    @Published var showsHelp = false
    /// The first key of a sequence, such as G, while the second is awaited.
    @Published var chord: String?
    @Published var peek: Bool {
        didSet { defaults?.set(peek, forKey: Self.peekKey) }
    }
    @Published var hidden: Set<BoardColumn> {
        didSet { defaults?.set(hidden.map(\.rawValue).sorted(), forKey: Self.hiddenKey) }
    }

    private let defaults: UserDefaults?

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        peek = defaults?.object(forKey: Self.peekKey) as? Bool ?? true
        hidden = Set((defaults?.array(forKey: Self.hiddenKey) as? [Int] ?? []).compactMap(BoardColumn.init(rawValue:)))
    }
}

@MainActor
private final class BoardWindow: NSWindow {
    var handleKey: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !event.modifierFlags.contains(.command), handleKey?(event) == true { return }
        super.sendEvent(event)
    }

    /// ⌘K, ⌘A, ⌘Z, ⌘F and ⌘⇧C are the board's; the rest, such as ⌘W, ⌘C and ⌃⌘F, go on to the menus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.contains(.command), handleKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The board: every current chat as a card in a column for its state, in an ordinary window you can keep
/// open, full screen if you like. Everything on it has a key: ⌘K finds any command by name and ? lists
/// them all. While it is open Side Eye has a Dock icon and takes part in ⌘Tab, and it opens again at login
/// if it was open when Side Eye quit.
@MainActor
final class BoardController: NSObject, NSWindowDelegate {
    static let openKey = "boardOpen"
    static let fullScreenKey = "boardFullScreen"

    private let store: SessionStore
    let model: CockpitModel
    let board: BoardModel
    private let projects: ProjectSorter
    let briefs: CodexBriefs
    private let loader: EvidenceLoader
    private let defaults: UserDefaults?
    private let remembersFrame: Bool
    private var window: BoardWindow?
    private var rowsWatch: AnyCancellable?
    private var briefWatch: AnyCancellable?
    private var chordTimeout: DispatchWorkItem?
    private var terminating = false
    /// Where the focus was, so archiving a chat moves it to the card that takes its place.
    private var focusPlace: (column: BoardColumn, index: Int)?

    var onOpen: ((Session) -> Void)?
    var onHide: (([Session]) -> Void)?
    var onLater: (([Session]) -> Void)?
    var onTogglePin: ((Session) -> Void)?
    var onUndo: (() -> Void)?
    var onShowSettings: (() -> Void)?
    var onReport: ((String) -> Void)?
    /// True while the board can be seen, so working chats get fresh summaries only then.
    var onWatching: ((Bool) -> Void)?

    var isShowing: Bool { window?.isVisible == true }

    init(store: SessionStore, defaults: UserDefaults?, projects: ProjectSorter, briefs: CodexBriefs,
         remembersFrame: Bool = true) {
        self.store = store
        self.defaults = defaults
        self.projects = projects
        self.briefs = briefs
        self.remembersFrame = remembersFrame
        model = CockpitModel(defaults: nil)
        board = BoardModel(defaults: defaults)
        board.onSearch = { [weak store] in store?.searchHistory($0, in: .board) }
        loader = EvidenceLoader(model: model, defaults: defaults)
        super.init()
    }

    // MARK: Columns

    /// The chats in each column, the most pressing first: unread replies before read ones, then the latest.
    static func lanes(_ rows: [SessionRow], workingStart: (String) -> Date? = { _ in nil },
                      project: (Session) -> String? = { $0.workspace }, query: String? = nil) -> [BoardLane] {
        let sections = CockpitModel.sections(rows, grouping: .status, query: query,
                                             workingStart: workingStart, project: project)
        return BoardColumn.allCases.map { column in
            BoardLane(column: column, rows: sections.first { $0.id == "status:\(column.group.rawValue)" }?.rows ?? [])
        }
    }

    /// Every column, filtered, hidden ones included.
    var lanes: [BoardLane] {
        let rows = store.cockpitRows
        let assigned = ProjectSorter.assign(rows.map(\.session), memory: projects.memory)
        return Self.lanes(rows, workingStart: store.workingStart, project: { assigned[$0.id] }, query: board.filter)
    }

    /// The columns on screen.
    var visibleLanes: [BoardLane] { lanes.filter { !board.hidden.contains($0.column) } }

    var focusedRow: SessionRow? {
        store.cockpitRows.first { $0.id == model.selectedID }
    }

    /// What the chat commands act on: the selected chats in board order, or else the one in focus.
    var targets: [SessionRow] {
        guard !board.marked.isEmpty else { return focusedRow.map { [$0] } ?? [] }
        let order = lanes.flatMap(\.rows).map(\.id)
        return store.cockpitRows.filter { board.marked.contains($0.id) }
            .sorted { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
    }

    // MARK: Showing

    /// `activate` false leaves the keyboard where it is: the scripted checks must not catch someone's typing.
    func show(activate: Bool = true) {
        let window = self.window ?? makeWindow()
        // A menu-bar app has no Dock icon and no place in ⌘Tab; a window you keep open wants both.
        NSApp.setActivationPolicy(.regular)
        if activate { (NSApp as FrontTaking).activate(ignoringOtherApps: true) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        defaults?.set(true, forKey: Self.openKey)

        if model.selectedID == nil || focusedRow == nil {
            let wanted = store.nextActionID
            model.selectedID = store.cockpitRows.contains { $0.id == wanted } ? wanted : nil
        }
        rememberPlace()
        // Two seconds after the chats change, Codex briefs whatever has something new, and the chat in
        // focus is read again if it changed.
        rowsWatch = store.$rows.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.rowsChanged() }
        }
        briefWatch = store.$rows.debounce(for: .seconds(2), scheduler: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshBriefs() }
        }
        projects.sort(store.cockpitRows.map(\.session))
        refreshBriefs()
        loadFocused()
        onWatching?(true)
    }

    /// Opens the board again at launch if it was open when Side Eye last quit, full screen if it was.
    func restoreIfNeeded() {
        guard defaults?.bool(forKey: Self.openKey) == true else { return }
        show()
        if defaults?.bool(forKey: Self.fullScreenKey) == true, let window, !window.styleMask.contains(.fullScreen) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { window.toggleFullScreen(nil) }
        }
    }

    func close() {
        window?.close()
    }

    /// Quitting leaves the board marked open, so it comes back with Side Eye.
    func prepareForTermination() {
        terminating = true
    }

    private func makeWindow() -> BoardWindow {
        let window = BoardWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 820),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false)
        window.title = "Side Eye Board"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentMinSize = NSSize(width: 860, height: 520)
        window.delegate = self
        window.contentView = NSHostingView(rootView: BoardView(controller: self, store: store, model: model,
                                                               board: board, projects: projects, briefs: briefs))
        window.handleKey = { [weak self] in self?.handleKey($0) ?? false }
        if let visible = NSScreen.main?.visibleFrame {
            window.setContentSize(NSSize(width: min(1320, visible.width - 80), height: min(820, visible.height - 60)))
        }
        window.center()
        if remembersFrame { window.setFrameAutosaveName("Side Eye Board") }
        self.window = window
        return window
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        rowsWatch = nil
        briefWatch = nil
        loader.cancel()
        board.palette = nil
        board.showsHelp = false
        board.chord = nil
        onWatching?(false)
        guard !terminating else { return }
        defaults?.set(false, forKey: Self.openKey)
        NSApp.setActivationPolicy(.accessory)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        defaults?.set(true, forKey: Self.fullScreenKey)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if !terminating { defaults?.set(false, forKey: Self.fullScreenKey) }
    }

    /// Hidden behind other windows, minimized or on another Space, the board stops asking for fresh
    /// summaries of working chats.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, window.isVisible else { return }
        onWatching?(window.occlusionState.contains(.visible))
    }

    // MARK: Focus

    func focus(_ id: String?) {
        model.selectedID = id
        rememberPlace()
        loadFocused()
        if let id { briefs.focusID = id }
    }

    /// A click: ⌘ adds the card to the selection or takes it out, ⇧ selects from the focus to the card.
    func click(_ id: String, command: Bool, shift: Bool) {
        if command {
            if board.marked.contains(id) { board.marked.remove(id) } else { board.marked.insert(id) }
        } else if shift, let from = model.selectedID,
                  let lane = visibleLanes.first(where: { lane in lane.rows.contains { $0.id == id } }),
                  let start = lane.rows.firstIndex(where: { $0.id == from }),
                  let end = lane.rows.firstIndex(where: { $0.id == id }) {
            board.marked.formUnion(lane.rows[min(start, end)...max(start, end)].map(\.id))
        }
        focus(id)
    }

    private func rememberPlace() {
        guard let id = model.selectedID else { focusPlace = nil; return }
        for lane in lanes {
            if let index = lane.rows.firstIndex(where: { $0.id == id }) {
                focusPlace = (lane.column, index)
                return
            }
        }
    }

    private func loadFocused() {
        if let row = focusedRow { loader.request([row.session], first: true) }
    }

    private func refreshBriefs() {
        guard isShowing else { return }
        if let id = model.selectedID { briefs.focusID = id }
        briefs.refresh(store.cockpitRows.map(\.session), all: true)
    }

    private func rowsChanged() {
        guard isShowing else { return }
        let ids = Set(store.cockpitRows.map(\.id))
        if !board.marked.isSubset(of: ids) { board.marked.formIntersection(ids) }
        if model.selectedID != nil, focusedRow == nil {
            // The chat in focus was archived or moved to Later: the card that took its place has focus.
            if let place = focusPlace, let lane = lanes.first(where: { $0.column == place.column }), !lane.rows.isEmpty {
                model.selectedID = lane.rows[min(place.index, lane.rows.count - 1)].id
            } else {
                model.selectedID = nil
            }
        }
        rememberPlace()
        loadFocused()
    }

    /// Where the focus is among the columns on screen, if it is on one.
    private var focusIndex: (lanes: [BoardLane], column: Int, index: Int)? {
        let lanes = visibleLanes
        guard let id = model.selectedID,
              let column = lanes.firstIndex(where: { $0.rows.contains { $0.id == id } }),
              let index = lanes[column].rows.firstIndex(where: { $0.id == id }) else { return nil }
        return (lanes, column, index)
    }

    private func focusFirst() {
        if let first = visibleLanes.first(where: { !$0.rows.isEmpty }) { focus(first.rows[0].id) }
    }

    /// ↑↓ within a column, ←→ to the next column that has cards, keeping about the same height.
    private func move(dx: Int, dy: Int) {
        guard let (lanes, column, index) = focusIndex else { focusFirst(); return }
        if dy != 0 {
            let rows = lanes[column].rows
            focus(rows[max(0, min(rows.count - 1, index + dy))].id)
            return
        }
        var target = column + dx
        while lanes.indices.contains(target), lanes[target].rows.isEmpty { target += dx }
        guard lanes.indices.contains(target) else { return }
        let rows = lanes[target].rows
        focus(rows[min(index, rows.count - 1)].id)
    }

    // MARK: Commands

    /// The palette's name for a command, which says what it will act on.
    func paletteTitle(_ action: BoardAction) -> String {
        let count = targets.count
        let many = count > 1
        switch action {
        case .archive: return many ? "Archive \(count) chats" : "Archive"
        case .later: return many ? "Move \(count) chats to Later" : "Move to Later"
        case .favorite: return many ? "Favorite or unfavorite \(count) chats" : "Favorite or unfavorite"
        case .toggleRead: return many ? "Mark \(count) chats read or unread" : "Mark read or unread"
        case .rebrief: return many ? "Brief \(count) chats again with Codex" : "Brief again with Codex"
        case .copyBrief: return many ? "Copy \(count) briefs" : "Copy the brief"
        case .toggleWorking, .toggleNeedsYou, .toggleReview, .toggleIdle:
            guard let column = action.column else { return action.title }
            return (board.hidden.contains(column) ? "Show " : "Hide ") + column.title
        default: return action.title
        }
    }

    /// The palette's lines for its query: commands that fit, then chats that do.
    func paletteItems(_ query: String) -> [BoardPaletteItem] {
        let hasChat = !targets.isEmpty
        var commands: [(score: Int, order: Int, item: BoardPaletteItem)] = []
        for (order, action) in BoardAction.allCases.enumerated() where action.inPalette && (hasChat || !action.needsChat) {
            if action == .rebrief && !briefs.isEnabled { continue }
            let title = paletteTitle(action)
            if let score = BoardAction.score(query, title) {
                commands.append((score, order, .action(action, title: title)))
            }
        }
        var items = commands.sorted { ($0.score, $0.order) < ($1.score, $1.order) }.map(\.item)
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return items }
        let rows = store.cockpitRows
        let assigned = ProjectSorter.assign(rows.map(\.session), memory: projects.memory)
        let all = Self.lanes(rows, workingStart: store.workingStart, project: { assigned[$0.id] })
        var chats: [(score: Int, order: Int, item: BoardPaletteItem)] = []
        for lane in all {
            for row in lane.rows {
                let name = [row.session.title, assigned[row.id] ?? "", row.session.source.name, row.session.detail,
                            row.session.repository ?? ""].joined(separator: " ")
                if let score = BoardAction.score(query, row.session.title) ?? BoardAction.score(query, name).map({ $0 + 4 }) {
                    chats.append((score, chats.count, .chat(row, column: lane.column)))
                }
            }
        }
        items += chats.sorted { ($0.score, $0.order) < ($1.score, $1.order) }.map(\.item)
        if board.palette?.query == query {
            items += store.historyMatches(in: .board).map { .chat($0, column: nil) }
        }
        return items
    }

    func runPalette(_ item: BoardPaletteItem, openChat: Bool = false) {
        switch item {
        case .action(let action, _):
            board.palette = nil
            perform(action)
        case .chat(let row, let column):
            guard let column, !openChat else {
                onOpen?(row.session)
                board.palette = nil
                return
            }
            board.palette = nil
            board.hidden.remove(column)
            if !lanes.contains(where: { lane in lane.rows.contains { $0.id == row.id } }) {
                board.filter = nil
                board.typing = false
            }
            focus(row.id)
        }
    }

    func perform(_ action: BoardAction) {
        if action != .escape { board.chord = nil }
        switch action {
        case .moveDown: move(dx: 0, dy: 1)
        case .moveUp: move(dx: 0, dy: -1)
        case .moveLeft: move(dx: -1, dy: 0)
        case .moveRight: move(dx: 1, dy: 0)
        case .columnTop, .columnBottom:
            guard let (lanes, column, _) = focusIndex else { focusFirst(); return }
            let rows = lanes[column].rows
            focus((action == .columnTop ? rows.first : rows.last)?.id)
        case .nextAttention: nextAttention()
        case .goWorking, .goNeedsYou, .goReview, .goIdle:
            guard let column = action.column else { return }
            board.hidden.remove(column)
            if let first = lanes.first(where: { $0.column == column })?.rows.first {
                focus(first.id)
            } else {
                onReport?("No chats in \(column.title)")
            }
        case .filter:
            if board.filter == nil { board.filter = "" }
            board.typing = true
        case .mark:
            guard let id = model.selectedID else { focusFirst(); return }
            if board.marked.contains(id) { board.marked.remove(id) } else { board.marked.insert(id) }
        case .markDown, .markUp:
            guard let id = model.selectedID else { focusFirst(); return }
            board.marked.insert(id)
            move(dx: 0, dy: action == .markDown ? 1 : -1)
            if let id = model.selectedID { board.marked.insert(id) }
        case .markAll:
            board.marked = Set(visibleLanes.flatMap(\.rows).map(\.id))
        case .clearMarks:
            board.marked = []
        case .open:
            if let row = focusedRow ?? targets.first { onOpen?(row.session) }
        case .archive, .later:
            let sessions = targets.map(\.session)
            guard !sessions.isEmpty else { return }
            if action == .archive { onHide?(sessions) } else { onLater?(sessions) }
            board.marked.subtract(sessions.map(\.id))
        case .favorite:
            let rows = targets
            for row in rows { onTogglePin?(row.session) }
            if rows.count > 1 { onReport?("Updated Favorites for \(rows.count) chats") }
        case .toggleRead:
            let rows = targets
            guard !rows.isEmpty else { return }
            let unread = rows.allSatisfy { $0.needsReview || $0.isManuallyUnread }
            for row in rows {
                if unread { store.markRead(row.session) } else { store.markUnread(row.session) }
            }
            let what = rows.count == 1 ? "“\(rows[0].session.title)”" : "\(rows.count) chats"
            onReport?("Marked \(what) \(unread ? "read" : "unread")")
        case .rebrief:
            let rows = targets
            guard !rows.isEmpty else { return }
            guard briefs.isEnabled else {
                onReport?("Turn on Brief chats with Codex in Settings → General")
                return
            }
            for row in rows { briefs.refreshNow(row.session) }
            onReport?(rows.count == 1 ? "Codex is briefing “\(rows[0].session.title)”" : "Codex is briefing \(rows.count) chats")
        case .copyBrief:
            let rows = targets
            guard !rows.isEmpty else { return }
            let text = rows.map(briefText).joined(separator: "\n\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            onReport?(rows.count == 1 ? "Copied the brief of “\(rows[0].session.title)”" : "Copied \(rows.count) briefs")
        case .undo:
            onUndo?()
        case .peek:
            board.peek.toggle()
            if board.peek, model.selectedID == nil { focusFirst() }
        case .detailDown:
            model.detailPage += 1
        case .detailUp:
            model.detailPage = max(0, model.detailPage - 1)
        case .palette:
            board.showsHelp = false
            board.palette = board.palette == nil ? BoardPalette() : nil
        case .help:
            board.palette = nil
            board.showsHelp.toggle()
        case .escape:
            if board.chord != nil { board.chord = nil }
            else if board.filter != nil { board.filter = nil; board.typing = false }
            else if !board.marked.isEmpty { board.marked = [] }
            else if model.selectedID != nil { focus(nil) }
        case .toggleWorking, .toggleNeedsYou, .toggleReview, .toggleIdle:
            guard let column = action.column else { return }
            toggle(column)
        case .fullScreen: window?.toggleFullScreen(nil)
        case .settings: onShowSettings?()
        case .closeBoard: close()
        }
    }

    private func toggle(_ column: BoardColumn) {
        if board.hidden.contains(column) {
            board.hidden.remove(column)
            return
        }
        guard board.hidden.count < BoardColumn.allCases.count - 1 else {
            onReport?("One column stays on the board")
            return
        }
        board.hidden.insert(column)
        if let id = model.selectedID, lanes.first(where: { $0.column == column })?.rows.contains(where: { $0.id == id }) == true {
            focus(nil)
            focusFirst()
        }
        onReport?("Hid \(column.title). ⇧\(column.rawValue + 1) shows it again")
    }

    /// N: the next chat that asks something of you, a question first, then an unread reply.
    private func nextAttention() {
        let lanes = visibleLanes
        let waiting = (lanes.first { $0.column == .needsYou }?.rows ?? [])
            + (lanes.first { $0.column == .review }?.rows.filter(\.needsReview) ?? [])
        guard !waiting.isEmpty else { onReport?("Nothing needs you"); return }
        let index = waiting.firstIndex { $0.id == model.selectedID }.map { ($0 + 1) % waiting.count } ?? 0
        focus(waiting[index].id)
    }

    private func briefText(_ row: SessionRow) -> String {
        var lines = ["\(row.session.title) (\(row.session.source.name), \(row.statusLabel))"]
        if briefs.isEnabled, let brief = briefs.brief(for: row.id) {
            lines += [brief.headline, "Story: \(brief.story)", "Now: \(brief.now)", "So what: \(brief.soWhat)"]
        } else if let summary = row.session.stateSummary {
            lines.append(summary)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Keys

    private static let typed = CharacterSet.alphanumerics
        .union(.punctuationCharacters).union(.symbols).union(CharacterSet(charactersIn: " "))

    /// Keys that may repeat while held: moving. The rest act once per press.
    private static let repeatable: Set<BoardAction> = [.moveDown, .moveUp, .moveLeft, .moveRight, .markDown, .markUp,
                                                       .detailDown, .detailUp]

    private func handleKey(_ event: NSEvent) -> Bool {
        let press = BoardAction.Press(event)
        if board.palette != nil { return paletteKey(press, event) }
        if board.showsHelp {
            if press.command { return false }
            if press.code == 53 || press.text == "?" { board.showsHelp = false }
            return true
        }
        if board.typing, filterKey(press, event) { return true }
        if let chord = board.chord {
            board.chord = nil
            chordTimeout?.cancel()
            if let action = BoardAction.action(for: press, chord: chord) { perform(action) }
            return !press.command
        }
        if !press.command, !press.control, !press.option, !press.shift, press.letter == BoardAction.chordKey {
            startChord(BoardAction.chordKey)
            return true
        }
        guard let action = BoardAction.action(for: press, chord: nil) else {
            // Plain keys that do nothing are kept from the window, which would beep; ⌘ keys go to the menus.
            return !press.command && !press.control
        }
        if event.isARepeat, !Self.repeatable.contains(action) { return true }
        perform(action)
        return true
    }

    private func startChord(_ key: String) {
        board.chord = key
        chordTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.board.chord = nil }
        chordTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timeout)
    }

    /// Typing into the filter. Arrows still move; Return or ↓ goes back to the board, keeping the filter.
    private func filterKey(_ press: BoardAction.Press, _ event: NSEvent) -> Bool {
        guard !press.command, !press.control else { return false }
        let query = board.filter ?? ""
        switch press.code {
        case 53:
            board.filter = nil
            board.typing = false
        case 36, 76, 125:
            board.typing = false
            if focusIndex == nil { focusFirst() }
        case 123, 124, 126:
            return false
        case 51, 117:
            if press.option { board.filter = SessionStore.droppingLastWord(from: query) }
            else if query.isEmpty { board.filter = nil; board.typing = false }
            else { board.filter = String(query.dropLast()) }
        default:
            guard let text = event.characters, !text.isEmpty,
                  text.unicodeScalars.allSatisfy({ Self.typed.contains($0) }) else { return true }
            board.filter = String((query + text).prefix(80))
        }
        if focusIndex == nil, board.filter != nil { focusFirst() }
        return true
    }

    private func paletteKey(_ press: BoardAction.Press, _ event: NSEvent) -> Bool {
        guard var palette = board.palette else { return false }
        let items = paletteItems(palette.query)
        if press.command && press.letter == "k" || press.code == 53 {
            board.palette = nil
            return true
        }
        switch press.code {
        case 36, 76:
            if items.indices.contains(palette.index) { runPalette(items[palette.index], openChat: press.command) }
            return true
        case 125, 126:
            palette.index = max(0, min(items.count - 1, palette.index + (press.code == 125 ? 1 : -1)))
        case 51, 117:
            palette.query = press.option ? SessionStore.droppingLastWord(from: palette.query) : String(palette.query.dropLast())
            palette.index = 0
        default:
            if press.control, ["n", "j", "p", "k"].contains(press.letter) {
                let down = press.letter == "n" || press.letter == "j"
                palette.index = max(0, min(items.count - 1, palette.index + (down ? 1 : -1)))
            } else if press.command || press.control {
                return press.command ? false : true
            } else if let text = event.characters, !text.isEmpty,
                      text.unicodeScalars.allSatisfy({ Self.typed.contains($0) }) {
                palette.query = String((palette.query + text).prefix(80))
                palette.index = 0
            }
        }
        board.palette = palette
        return true
    }

    // MARK: Checks

    var frame: NSRect { window?.frame ?? .zero }

    func sendTestKey(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = []) {
        guard let window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return }
        if flags.contains(.command) { _ = window.performKeyEquivalent(with: event) } else { window.sendEvent(event) }
    }

    /// Sends a key the way typing arrives: through the app, which offers ⌘ keys to the window and then to
    /// the menus. False when the board is not the key window, so the key could not reach it.
    func sendThroughApp(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = []) -> Bool {
        guard let window, NSApp.keyWindow === window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: text,
                                           charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) else { return false }
        NSApp.sendEvent(event)
        return true
    }

    func render(to url: URL) {
        guard let view = window?.contentView else { return }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }
}

// MARK: - View

struct BoardView: View {
    let controller: BoardController
    @ObservedObject var store: SessionStore
    @ObservedObject var model: CockpitModel
    @ObservedObject var board: BoardModel
    @ObservedObject var projects: ProjectSorter
    @ObservedObject var briefs: CodexBriefs

    @Environment(\.colorScheme) private var colorScheme
    private var colors: OverlayColors { OverlayColors(dark: colorScheme == .dark) }

    var body: some View {
        let current = store.cockpitRows
        let assigned = ProjectSorter.assign(current.map(\.session), memory: projects.memory)
        let lanes = BoardController.lanes(current, workingStart: store.workingStart, project: { assigned[$0.id] },
                                          query: board.filter)
        let visible = lanes.filter { !board.hidden.contains($0.column) }
        let focused = current.first { $0.id == model.selectedID }
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                topBar(shown: visible.reduce(0) { $0 + $1.rows.count })
                Rectangle().fill(colors.divider).frame(height: 1)
                HStack(spacing: 0) {
                    columns(visible, project: { assigned[$0.id] }, now: context.date)
                        .background(colors.surface)
                        .onTapGesture { controller.focus(nil) }
                    if board.peek, let focused {
                        Rectangle().fill(colors.divider).frame(width: 1)
                        CockpitDetail(row: focused, evidence: model.evidence[focused.id]?.value,
                                      loading: !model.hasEvidence(focused.session),
                                      transcriptsOn: UserDefaults.standard.bool(forKey: SessionSummaryProvider.preferenceKey),
                                      brief: briefState(focused.session),
                                      isFavorite: store.isPinned(focused.id), page: model.detailPage,
                                      colors: colors, now: context.date, open: { controller.perform(.open) })
                            .id(focused.id)
                            .frame(width: 440)
                            .frame(maxHeight: .infinity)
                            .background(colors.surface)
                    }
                }
            }
            .overlay(alignment: .bottom) { bottomStack.padding(.bottom, 18) }
        }
        .background(colors.surface)
        .overlay {
            if let palette = board.palette {
                BoardPaletteView(palette: palette, items: controller.paletteItems(palette.query),
                                 context: paletteContext, colors: colors, searching: store.searchingHistory(in: .board),
                                 run: { controller.runPalette($0) }, close: { board.palette = nil })
            } else if board.showsHelp {
                BoardHelpView(colors: colors, close: { board.showsHelp = false })
            }
        }
    }

    private var paletteContext: String? {
        let targets = controller.targets
        if targets.count > 1 { return "\(targets.count) chats" }
        return targets.first?.session.title
    }

    // MARK: Top bar

    private func topBar(shown: Int) -> some View {
        HStack(spacing: 12) {
            Text("Board")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(colors.primary)
            if let filter = board.filter {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(colors.secondary)
                    Text(filter.isEmpty ? "Filter chats" : filter)
                        .foregroundStyle(filter.isEmpty ? colors.tertiary : colors.primary)
                    if board.typing { Rectangle().fill(colors.accent).frame(width: 1.5, height: 14) }
                    Text(shown == 1 ? "1 chat" : "\(shown) chats")
                        .foregroundStyle(colors.secondary)
                        .padding(.leading, 4)
                    KeyCap(key: "esc", colors: colors)
                }
                .font(.system(size: 12.5))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(colors.inset, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(board.typing ? colors.accent.opacity(0.6) : colors.divider) }
            } else {
                barButton("Filter", key: "/", help: "Filter chats (/)") { controller.perform(.filter) }
            }
            if !board.hidden.isEmpty {
                let names = BoardColumn.allCases.filter { board.hidden.contains($0) }
                Button { controller.perform(names[0].toggleAction) } label: {
                    Text(names.map(\.title).joined(separator: ", ") + " hidden")
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.tertiary)
                }
                .buttonStyle(.plain)
                .help(names.map { "⇧\($0.rawValue + 1) shows \($0.title)" }.joined(separator: " · "))
            }
            Spacer(minLength: 8)
            tally
            barButton("Commands", key: "⌘K", help: "Command palette (⌘K)") { controller.perform(.palette) }
            barButton("Shortcuts", key: "?", help: "Keyboard shortcuts (?)") { controller.perform(.help) }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    private func barButton(_ title: String, key: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12)).foregroundStyle(colors.secondary)
                KeyCap(key: key, colors: colors)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var tally: some View {
        let rows = store.cockpitRows
        let needs = rows.filter { $0.session.status == .needsInput }.count
        let review = rows.filter { $0.session.status == .ready && $0.needsReview }.count
        let working = rows.filter { $0.session.status == .working }.count
        return HStack(spacing: 12) {
            tallyItem(.needsInput, needs, "needs you")
            tallyItem(.finished, review, "to review")
            tallyItem(.working, working, "working")
        }
        .padding(.trailing, 6)
    }

    private func tallyItem(_ group: SessionGroup, _ count: Int, _ label: String) -> some View {
        HStack(spacing: 5) {
            GroupGlyph(group: group, colors: colors)
            Text("\(count) \(label)")
                .font(.system(size: 12, weight: count > 0 ? .medium : .regular).monospacedDigit())
                .foregroundStyle(count > 0 ? GroupGlyph.tint(group, colors) : colors.tertiary)
        }
        .opacity(count > 0 ? 1 : 0.6)
        .fixedSize()
    }

    // MARK: Columns

    /// The columns share the width down to 250 points each; past that they scroll sideways, keeping the
    /// one in focus in view.
    private func columns(_ lanes: [BoardLane], project: @escaping (Session) -> String?, now: Date) -> some View {
        GeometryReader { geometry in
            let count = CGFloat(max(1, lanes.count))
            let room = geometry.size.width - 28 - 12 * (count - 1)
            let width = max(250, room / count)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: width * count > room + 1) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(lanes) { lane in
                            column(lane, project: project, now: now)
                                .frame(width: width)
                                .id("column-\(lane.column.rawValue)")
                        }
                    }
                    .padding(14)
                    .frame(height: geometry.size.height)
                }
                .onChange(of: model.selectedID) { _, id in
                    guard let id, let lane = lanes.first(where: { lane in lane.rows.contains { $0.id == id } }) else { return }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("column-\(lane.column.rawValue)") }
                }
            }
        }
    }

    private func column(_ lane: BoardLane, project: @escaping (Session) -> String?, now: Date) -> some View {
        let tint = GroupGlyph.tint(lane.column.group, colors)
        let unread = lane.column == .review ? lane.rows.filter(\.needsReview).count : lane.rows.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                GroupGlyph(group: lane.column.group, colors: colors)
                Text(lane.column.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.primary)
                Text("\(unread)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(unread > 0 ? tint : colors.tertiary)
                if lane.column == .review, lane.rows.count > unread {
                    Text("\(lane.rows.count - unread) read")
                        .font(.system(size: 11))
                        .foregroundStyle(colors.tertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .help("G then \(lane.column.goAction.keys[0][1]) goes here · ⇧\(lane.column.rawValue + 1) hides it")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if lane.rows.isEmpty {
                            Text(board.filter == nil ? lane.column.emptyText : "No matches.")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                                .padding(.top, 4)
                        }
                        ForEach(lane.rows) { row in
                            card(row, project: project(row.session), now: now)
                                .id(row.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
                .onChange(of: model.selectedID) { _, id in
                    guard let id, lane.rows.contains(where: { $0.id == id }) else { return }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: nil) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(colors.inset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func card(_ row: SessionRow, project: String?, now: Date) -> some View {
        let brief = briefs.isEnabled ? briefs.brief(for: row.id) : nil
        return BoardCard(row: row, project: project, brief: brief,
                         updating: briefs.isEnabled && briefs.updating.contains(row.id),
                         focused: row.id == model.selectedID, marked: board.marked.contains(row.id),
                         colors: colors, now: now)
            .onTapGesture(count: 2) { controller.onOpen?(row.session) }
            .onTapGesture {
                let flags = NSEvent.modifierFlags
                controller.click(row.id, command: flags.contains(.command), shift: flags.contains(.shift))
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

    // MARK: Floating bars

    private var bottomStack: some View {
        VStack(spacing: 8) {
            if board.chord == BoardAction.chordKey {
                floating {
                    KeyCap(key: "G", colors: colors, prominent: true)
                    Text("then").font(.system(size: 11)).foregroundStyle(colors.tertiary)
                    ForEach(BoardColumn.allCases) { column in
                        HStack(spacing: 5) {
                            KeyCap(key: column.goAction.keys[0][1], colors: colors, prominent: true)
                            Text(column.title).font(.system(size: 12)).foregroundStyle(colors.primary)
                        }
                    }
                }
            }
            if !board.marked.isEmpty {
                floating {
                    Text("\(board.marked.count) selected")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.primary)
                        .padding(.trailing, 4)
                    hint("E", "Archive"); hint("L", "Later"); hint("F", "Favorite"); hint("U", "Read")
                    if briefs.isEnabled { hint("R", "Rebrief") }
                    hint("⌘⇧C", "Copy"); hint("X", "Unselect"); hint("esc", "Clear")
                }
            }
            if let notice = store.notice {
                floating {
                    Text(notice).font(.system(size: 12)).foregroundStyle(colors.primary).lineLimit(1)
                    if store.noticeOffersUndo { hint("Z", "Undo") }
                }
            }
        }
        .animation(.easeOut(duration: 0.12), value: board.chord)
        .animation(.easeOut(duration: 0.12), value: board.marked.isEmpty)
    }

    private func floating<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 12) { content() }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(colors.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(colors.divider) }
            .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            KeyCap(key: key, colors: colors)
            Text(label).font(.system(size: 11.5)).foregroundStyle(colors.secondary)
        }
        .fixedSize()
    }
}

/// One chat on the board: where it is, what it is, and what is happening in it now.
struct BoardCard: View {
    let row: SessionRow
    let project: String?
    let brief: ChatBrief?
    let updating: Bool
    let focused: Bool
    let marked: Bool
    let colors: OverlayColors
    let now: Date

    private var session: Session { row.session }

    /// The Codex brief's line when there is one that says more than the title, else the local summary.
    private var summary: String? {
        if let headline = brief?.headline, ProjectSorter.key(headline) != ProjectSorter.key(session.title) {
            return headline
        }
        return session.stateSummary
    }

    var body: some View {
        let quiet = CockpitModel.rank(row) >= 3
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if marked {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(colors.accent)
                } else {
                    SourceAppIcon(source: session.source, size: 13)
                }
                Text(project ?? session.source.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if row.needsReview {
                    Circle().fill(colors.accent).frame(width: 6, height: 6)
                }
                if let timestamp = row.timestamp {
                    RowTimestamp(date: timestamp, now: now, colors: colors)
                }
            }
            Text(session.title)
                .font(.system(size: 13, weight: row.needsReview || session.status == .needsInput ? .semibold : .medium))
                .foregroundStyle(colors.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let summary {
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.body)
                    .lineSpacing(1.5)
                    .lineLimit(3)
                    .truncationMode(.tail)
            }
            if let now = brief?.now, !now.isEmpty, !quiet, !Self.repeats(now, summary) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("NOW")
                        .font(.system(size: 9, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(GroupGlyph.tint(SessionGroup(row), colors))
                    Text(now)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            if updating {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small).scaleEffect(0.5).frame(width: 10, height: 10)
                    Text("Codex is updating the brief…")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(colors.tertiary)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(border, lineWidth: focused ? 1.5 : 1)
        }
        .opacity(quiet && !focused && !marked ? 0.78 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(focused || marked ? .isSelected : [])
    }

    /// A NOW line that opens the way the summary does says nothing new.
    static func repeats(_ now: String, _ summary: String?) -> Bool {
        guard let summary else { return false }
        let a = ProjectSorter.key(now), b = ProjectSorter.key(summary)
        let length = min(a.count, b.count, 40)
        return length > 0 && a.prefix(length) == b.prefix(length)
    }

    private var background: Color {
        if marked { return colors.accent.opacity(0.12) }
        return focused ? colors.selection : colors.surface
    }

    private var border: Color {
        if focused { return colors.accent }
        if marked { return colors.accent.opacity(0.45) }
        if session.status == .needsInput { return colors.input.opacity(0.55) }
        return colors.divider
    }
}

// MARK: - Palette and shortcuts

/// A key or a sequence of keys, and any other way to press it.
struct BoardKeys: View {
    let keys: [[String]]
    let colors: OverlayColors

    var body: some View {
        HStack(spacing: 5) {
            ForEach(Array(keys.enumerated()), id: \.offset) { index, sequence in
                if index > 0 { Text("or").font(.system(size: 10)).foregroundStyle(colors.tertiary) }
                ForEach(Array(sequence.enumerated()), id: \.offset) { step, key in
                    if step > 0 { Text("then").font(.system(size: 10)).foregroundStyle(colors.tertiary) }
                    KeyCap(key: key, colors: colors)
                }
            }
        }
    }
}

private struct BoardPaletteView: View {
    let palette: BoardPalette
    let items: [BoardPaletteItem]
    let context: String?
    let colors: OverlayColors
    let searching: Bool
    let run: (BoardPaletteItem) -> Void
    let close: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.16)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            card.padding(.top, 84)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let context {
                Text(context)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(colors.inset, in: RoundedRectangle(cornerRadius: 5))
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
            }
            HStack(spacing: 8) {
                Image(systemName: "command").foregroundStyle(colors.secondary)
                Text(palette.query.isEmpty ? "Type a command or a chat…" : palette.query)
                    .foregroundStyle(palette.query.isEmpty ? colors.tertiary : colors.primary)
                Rectangle().fill(colors.accent).frame(width: 1.5, height: 17)
                Spacer()
            }
            .font(.system(size: 15))
            .padding(.horizontal, 16)
            .frame(height: 48)
            Rectangle().fill(colors.divider).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if items.isEmpty {
                            Text(searching ? "Searching history…" : "No commands or chats match.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(colors.tertiary)
                                .padding(16)
                        }
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if case .chat = item, index == 0 || { if case .action = items[index - 1] { return true }; return false }() {
                                Text("CHATS")
                                    .font(.system(size: 10, weight: .semibold))
                                    .tracking(0.6)
                                    .foregroundStyle(colors.tertiary)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 10)
                                    .padding(.bottom, 4)
                            }
                            row(item, highlighted: index == palette.index)
                                .id(item.id)
                                .onTapGesture { run(item) }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(height: listHeight)
                .onChange(of: palette.index) { _, index in
                    if items.indices.contains(index) { proxy.scrollTo(items[index].id) }
                }
            }
            Rectangle().fill(colors.divider).frame(height: 1)
            HStack(spacing: 14) {
                hint("↑↓", "Move")
                if items.indices.contains(palette.index), case .chat(_, nil) = items[palette.index] {
                    hint("↵", "Open in its app")
                } else {
                    hint("↵", "Run")
                    if items.indices.contains(palette.index), case .chat = items[palette.index] { hint("⌘↵", "Open in its app") }
                }
                Spacer()
                hint("esc", "Close")
            }
            .padding(.horizontal, 16)
            .frame(height: 34)
        }
        .frame(width: 600)
        .background(colors.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(colors.divider) }
        .shadow(color: .black.opacity(0.22), radius: 30, y: 10)
    }

    /// As tall as its lines, up to twelve of them.
    private var listHeight: CGFloat {
        guard !items.isEmpty else { return 56 }
        let chats = items.contains { if case .chat = $0 { return true }; return false }
        return min(420, CGFloat(items.count) * 34 + (chats ? 30 : 0) + 12)
    }

    @ViewBuilder
    private func row(_ item: BoardPaletteItem, highlighted: Bool) -> some View {
        HStack(spacing: 10) {
            switch item {
            case let .action(action, title):
                Text(title).font(.system(size: 13)).foregroundStyle(colors.primary)
                Spacer(minLength: 12)
                Text(action.group.rawValue).font(.system(size: 11)).foregroundStyle(colors.tertiary)
                BoardKeys(keys: [action.keys[0]], colors: colors)
            case let .chat(row, column):
                SourceAppIcon(source: row.session.source, size: 14)
                Text(row.session.title).font(.system(size: 13)).foregroundStyle(colors.primary).lineLimit(1)
                Spacer(minLength: 12)
                if let column { GroupGlyph(group: column.group, colors: colors) }
                Text(column?.title ?? "History").font(.system(size: 11)).foregroundStyle(colors.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(highlighted ? colors.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            KeyCap(key: key, colors: colors)
            Text(label).font(.system(size: 11)).foregroundStyle(colors.secondary)
        }
    }
}

/// ?: every shortcut, from the same list the keys and the palette use.
private struct BoardHelpView: View {
    let colors: OverlayColors
    let close: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.16)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Keyboard shortcuts")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(colors.primary)
                    Spacer()
                    Text("⌘K finds any of these by name")
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.tertiary)
                    KeyCap(key: "esc", colors: colors).padding(.leading, 8)
                }
                .padding(.horizontal, 20)
                .frame(height: 52)
                Rectangle().fill(colors.divider).frame(height: 1)
                ScrollView {
                    HStack(alignment: .top, spacing: 28) {
                        VStack(alignment: .leading, spacing: 18) {
                            group(.navigate)
                            group(.select)
                        }
                        VStack(alignment: .leading, spacing: 18) {
                            group(.chats)
                            group(.view)
                            group(.window)
                        }
                    }
                    .padding(20)
                }
            }
            .frame(width: 820)
            .frame(maxHeight: 640)
            .fixedSize(horizontal: false, vertical: true)
            .background(colors.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(colors.divider) }
            .shadow(color: .black.opacity(0.22), radius: 30, y: 10)
            .padding(24)
        }
    }

    private func group(_ group: BoardAction.Group) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(group.rawValue.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(colors.secondary)
            ForEach(BoardAction.allCases.filter { $0.group == group }) { action in
                HStack(spacing: 10) {
                    Text(action.title).font(.system(size: 12.5)).foregroundStyle(colors.body)
                    Spacer(minLength: 10)
                    BoardKeys(keys: action.keys, colors: colors)
                }
                .frame(height: 22)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
