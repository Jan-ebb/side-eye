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
    let projects: [BoardLaneProject]
    var id: Int { column.rawValue }
    var rows: [SessionRow] { projects.flatMap(\.rows) }
}

struct BoardLaneProject: Identifiable, Equatable {
    let id: String
    let title: String
    let rows: [SessionRow]
}

struct BoardLayout {
    let projects: [CockpitSection]
    let selectedProject: CockpitSection?
    let lanes: [BoardLane]
}

/// What the board shows besides the chats: the selection, the filter, the palette and the sheets. The
/// chat in focus and what was read about it stay in a `CockpitModel`, so the detail pane is the cockpit's.
@MainActor
final class BoardModel: ObservableObject {
    static let peekKey = "boardPeek"
    static let hiddenKey = "boardHiddenColumns"
    static let modeKey = "boardMode"
    static let depthKey = "zoomDepth"

    /// Chats picked with X, ⇧↑↓, ⌘A or ⌘-click; the chat actions act on all of them.
    @Published var marked: Set<String> = []
    /// Nil shows every project.
    @Published var projectID: String?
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

    @Published var mode: BoardMode {
        didSet { defaults?.set(mode.rawValue, forKey: Self.modeKey) }
    }
    /// How much of every chat Zoom shows, and the chats opened or closed on their own.
    @Published var depth: ZoomDepth {
        didSet { defaults?.set(depth.rawValue, forKey: Self.depthKey) }
    }
    @Published var ownDepth: [String: ZoomDepth] = [:]
    /// Zoom shows only the chats with this status. Like a filter, it isn't remembered.
    @Published var only: ZoomStatus?
    @Published var scroll = ZoomScroll()

    private let defaults: UserDefaults?

    func depth(of id: String) -> ZoomDepth { ownDepth[id] ?? depth }

    /// `briefed`: Zoom lives from Codex's verdicts, so without them the board opens in columns until you choose.
    init(defaults: UserDefaults?, briefed: Bool = false) {
        self.defaults = defaults
        mode = defaults?.string(forKey: Self.modeKey).flatMap(BoardMode.init) ?? (briefed ? .zoom : .columns)
        depth = (defaults?.object(forKey: Self.depthKey) as? Int).flatMap(ZoomDepth.init) ?? .verdict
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

/// The board: every current chat grouped by project in a column for its state, in a window you can keep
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
    private var projectsWatch: AnyCancellable?
    private var briefWatch: AnyCancellable?
    private var chordTimeout: DispatchWorkItem?
    private var terminating = false
    /// Where the focus was, so archiving a chat moves it to the one that takes its place. Zoom has no columns.
    private var focusPlace: (column: BoardColumn?, index: Int)?
    let zoomFrames = ZoomFrames()

    var onOpen: ((Session) -> Void)?
    var onHide: (([Session]) -> Void)?
    var onLater: (([Session]) -> Void)?
    var onTogglePin: ((Session) -> Void)?
    var onUndo: (() -> Void)?
    /// One of the answers Zoom offers for a chat that waits for you.
    var onAnswer: ((String, Session) -> Void)?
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
        board = BoardModel(defaults: defaults, briefed: briefs.isEnabled)
        board.onSearch = { [weak store] in store?.searchHistory($0, in: .board) }
        loader = EvidenceLoader(model: model, defaults: defaults)
        super.init()
    }

    // MARK: Projects and columns

    func cardCopy(for row: SessionRow) -> BoardCardCopy {
        let current = briefs.isEnabled && briefs.isCurrent(row.session)
        return BoardCardCopy(row: row, brief: current ? briefs.brief(for: row.id) : nil)
    }

    /// Use the same project names, fallback groups, and urgency order as the cockpit. Filtering changes
    /// the cards inside a project, so the order and counts in the project list stay steady while typing.
    var layout: BoardLayout {
        let rows = store.cockpitRows
        let assigned = ProjectSorter.assign(rows.map(\.session), memory: projects.memory)
        // Zoom lists every project, so the project picked for the columns does not narrow it.
        let zooming = board.mode == .zoom
        return Self.layout(rows, projectID: zooming ? nil : board.projectID, query: board.filter,
                           workingStart: store.workingStart, project: { assigned[$0.id] },
                           cardText: { zooming ? self.zoomChat($0, in: nil).searchText : self.cardCopy(for: $0).searchText })
    }

    // MARK: Zoom

    private func zoomChat(_ row: SessionRow, in section: CockpitSection?) -> ZoomChat {
        ZoomChat(row: row, projectID: section?.id ?? "", project: section?.title ?? "", copy: cardCopy(for: row),
                 notes: briefs.currentNotes(row.session, workingSince: store.workingStart(row.id)),
                 story: briefs.isEnabled ? briefs.brief(for: row.id)?.story : nil)
    }

    /// The list Zoom shows. `board` saves working out the layout again when the caller has it.
    func zoomList(_ layout: BoardLayout? = nil) -> ZoomList {
        let layout = layout ?? self.layout
        let filtering = board.filter?.isEmpty == false
        return ZoomList.make(layout.projects.map { section in (section, section.rows.map { zoomChat($0, in: section) }) },
                             only: board.only,
                             matching: filtering ? Set(layout.lanes.flatMap(\.rows).map(\.id)) : nil)
    }

    /// The status of every chat by project, whatever the list leaves out.
    func statuses(_ layout: BoardLayout) -> [String: [ZoomStatus]] {
        layout.projects.reduce(into: [:]) { statuses, section in
            statuses[section.id] = section.rows.map { zoomChat($0, in: section).status }
        }
    }

    private func scroll(_ target: ZoomScroll.Target) {
        board.scroll = ZoomScroll(target: target, step: board.scroll.step + 1)
    }

    /// Opens one chat further or closes it a step. The rest of the list stays as it is.
    private func zoom(_ id: String, by step: Int) {
        let depth = board.depth(of: id).stepped(step)
        board.ownDepth[id] = depth == board.depth && depth == .verdict ? nil : depth
        scroll(.reveal)
    }

    /// A click on a verdict: a step deeper, and from the deepest level back to the verdict.
    func tapZoom(_ id: String) {
        focus(id)
        if board.depth(of: id) == .all { board.ownDepth[id] = .verdict; scroll(.reveal) } else { zoom(id, by: 1) }
    }

    func setDepth(_ depth: ZoomDepth) {
        board.ownDepth = [:]
        board.depth = depth
        scroll(.keep)
    }

    /// Leaves only the chats with this status, or brings the rest back.
    func show(only status: ZoomStatus) {
        board.only = board.only == status ? nil : status
        pruneMarks()
        if focusedRow == nil { focusFirst() }
        scroll(.top)
    }

    /// The next chat, open as far as this one was, so you can read on.
    private func stepZoom(_ by: Int) {
        let ids = visibleRows.map(\.id)
        guard let id = model.selectedID, let index = ids.firstIndex(of: id) else { focusFirst(); return }
        guard ids.indices.contains(index + by) else { return }
        let depth = board.ownDepth.removeValue(forKey: id)
        if let depth { board.ownDepth[ids[index + by]] = depth }
        focus(ids[index + by])
    }

    func jump(to id: String) {
        if !zoomList().sections.contains(where: { $0.id == id }) {
            board.only = nil
            board.filter = nil
            board.typing = false
        }
        guard let first = zoomList().sections.first(where: { $0.id == id })?.chats.first else { return }
        focus(first.id)
        scroll(.project(id))
    }

    func switchMode(to mode: BoardMode) {
        guard mode != board.mode else { return }
        let project = layout.projects.first { $0.id == board.projectID }
        board.mode = mode
        pruneMarks()
        if mode == .zoom, let project, focusedRow == nil || !project.rows.contains(where: { $0.id == model.selectedID }) {
            jump(to: project.id)
        } else if mode == .columns, let project, !project.rows.contains(where: { $0.id == model.selectedID }) {
            board.projectID = nil
        }
        if focusedRow == nil { focusFirst() }
        rememberPlace()
        loadFocused()
        scroll(.reveal)
    }

    func answer(_ text: String, _ row: SessionRow) {
        focus(row.id)
        onAnswer?(text, row.session)
    }

    static func layout(_ rows: [SessionRow], projectID: String? = nil, query: String? = nil,
                       workingStart: (String) -> Date? = { _ in nil },
                       project: (Session) -> String? = { $0.workspace },
                       cardText: (SessionRow) -> String = { _ in "" }) -> BoardLayout {
        let projects = CockpitModel.sections(rows, grouping: .project, query: nil,
                                             workingStart: workingStart, project: project)
        let selected = projects.first { $0.id == projectID }
        let scope = selected.map { [$0] } ?? projects
        let matches = query?.isEmpty == false
            ? CockpitModel.sections(scope.flatMap(\.rows), grouping: .project, query: query,
                                    workingStart: workingStart, project: project, extraText: cardText)
            : scope
        let rowsByProject = Dictionary(uniqueKeysWithValues: matches.map { ($0.id, $0.rows) })
        let lanes = BoardColumn.allCases.map { column in
            let groups = scope.compactMap { section -> BoardLaneProject? in
                let rows = rowsByProject[section.id, default: []].filter { SessionGroup($0) == column.group }
                guard !rows.isEmpty else { return nil }
                return BoardLaneProject(id: section.id, title: section.title, rows: rows)
            }
            return BoardLane(column: column, projects: groups)
        }
        return BoardLayout(projects: projects, selectedProject: selected, lanes: lanes)
    }

    /// Every column in the current scope, including hidden ones.
    var lanes: [BoardLane] { layout.lanes }

    /// The columns on screen.
    var visibleLanes: [BoardLane] { lanes.filter { !board.hidden.contains($0.column) } }

    /// The chats on screen, in order, in either view.
    var visibleRows: [SessionRow] {
        board.mode == .zoom ? zoomList().chats.map(\.row) : visibleLanes.flatMap(\.rows)
    }

    var focusedRow: SessionRow? {
        visibleRows.first { $0.id == model.selectedID }
    }

    /// What the chat commands act on: the selected chats in board order, or else the one in focus.
    var targets: [SessionRow] {
        let visible = visibleRows
        return board.marked.isEmpty ? visible.filter { $0.id == model.selectedID }
            : visible.filter { board.marked.contains($0.id) }
    }

    func selectProject(_ id: String?) {
        if board.mode == .zoom {
            if let id { jump(to: id) }
            return
        }
        guard id != board.projectID else { return }
        board.projectID = id
        board.marked.removeAll()
        board.typing = false
        if focusedRow == nil { focusFirst() }
    }

    /// The project of the chat in focus, which the project list lights up in Zoom.
    func zoomProject(_ layout: BoardLayout) -> CockpitSection? {
        layout.projects.first { $0.rows.contains { $0.id == model.selectedID } }
    }

    private func stepProject(_ offset: Int) {
        if board.mode == .zoom {
            let ids = layout.projects.map(\.id)
            guard !ids.isEmpty else { return }
            let current = zoomProject(layout).flatMap { ids.firstIndex(of: $0.id) }
            jump(to: ids[((current ?? (offset > 0 ? -1 : 0)) + offset + ids.count) % ids.count])
            return
        }
        let ids: [String?] = [nil] + layout.projects.map { Optional($0.id) }
        let current = ids.firstIndex(of: board.projectID) ?? 0
        selectProject(ids[(current + offset + ids.count) % ids.count])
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

        if board.projectID != nil, layout.selectedProject == nil { selectProject(nil) }
        if focusedRow == nil {
            if let wanted = store.nextActionID, visibleRows.contains(where: { $0.id == wanted }) {
                model.selectedID = wanted
            } else {
                focusFirst()
            }
        }
        rememberPlace()
        // Two seconds after the chats change, Codex briefs whatever has something new, and the chat in
        // focus is read again if it changed.
        rowsWatch = store.$rows.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.rowsChanged() }
        }
        // A brief can change the matches in an active filter even when the session itself is unchanged.
        let filteredUpdates = briefs.$memory.dropFirst().filter { [weak self] _ in
            self?.board.filter?.isEmpty == false
        }.map { _ in () }
        projectsWatch = projects.$memory.dropFirst().map { _ in () }.merge(with: filteredUpdates).sink { [weak self] _ in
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
        projectsWatch = nil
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
                  let rows = board.mode == .zoom ? visibleRows
                    : visibleLanes.first(where: { lane in lane.rows.contains { $0.id == id } })?.rows,
                  let start = rows.firstIndex(where: { $0.id == from }),
                  let end = rows.firstIndex(where: { $0.id == id }) {
            board.marked.formUnion(rows[min(start, end)...max(start, end)].map(\.id))
        }
        focus(id)
    }

    private func rememberPlace() {
        if board.mode == .zoom {
            focusPlace = visibleRows.firstIndex { $0.id == model.selectedID }.map { (nil, $0) }
        } else {
            focusPlace = focusIndex.map { ($0.lanes[$0.column].column, $0.index) }
        }
    }

    /// The detail beside the columns shows what was said. Zoom has its notes and reads nothing.
    private func loadFocused() {
        guard board.mode == .columns else { return }
        if let row = focusedRow { loader.request([row.session], first: true) }
    }

    private func refreshBriefs() {
        guard isShowing else { return }
        if let id = model.selectedID { briefs.focusID = id }
        briefs.refresh(store.cockpitRows.map(\.session), all: true)
    }

    private func rowsChanged() {
        guard isShowing else { return }
        projects.sort(store.cockpitRows.map(\.session))
        if board.projectID != nil, layout.selectedProject == nil { selectProject(nil) }
        pruneMarks()
        if model.selectedID != nil, focusedRow == nil {
            // Pick the card that took its place when possible, otherwise the most urgent visible card.
            let depth = model.selectedID.flatMap { board.ownDepth.removeValue(forKey: $0) }
            if board.mode == .zoom, let place = focusPlace {
                let rows = visibleRows
                let next = rows.isEmpty ? nil : rows[min(place.index, rows.count - 1)].id
                // Archiving an open chat opens the next one as far, as Next does.
                if let next, let depth { board.ownDepth[next] = depth }
                focus(next)
            } else if let place = focusPlace, let lane = visibleLanes.first(where: { $0.column == place.column }),
               !lane.rows.isEmpty {
                focus(lane.rows[min(place.index, lane.rows.count - 1)].id)
            } else {
                focusFirst()
            }
            return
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
        let rows = visibleRows
        if board.mode == .zoom { focus(rows.first?.id); return }
        focus(rows.min { CockpitModel.rank($0) < CockpitModel.rank($1) }?.id)
    }

    private func pruneMarks() {
        guard !board.marked.isEmpty else { return }
        let ids = Set(visibleRows.map(\.id))
        if !board.marked.isSubset(of: ids) { board.marked.formIntersection(ids) }
    }

    /// ↑↓ within a column, ←→ to the next column that has cards, keeping about the same height.
    private func move(dx: Int, dy: Int) {
        if board.mode == .zoom { stepZoom(dy); return }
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
    private func paletteTitle(_ action: BoardAction, count: Int) -> String {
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
        case .switchMode: return board.mode == .zoom ? "Show columns" : "Show the list"
        case .onlyWaiting: return board.only == .needsYou ? "Show every chat" : "Show only chats that need you"
        default: return action.title(in: board.mode)
        }
    }

    /// The palette searches all projects and chats even while the board is narrowed to a project.
    func paletteItems(_ query: String) -> [BoardPaletteItem] {
        let count = targets.count
        var commands: [(score: Int, order: Int, item: BoardPaletteItem)] = []
        for (order, action) in BoardAction.allCases.enumerated()
            where action.inPalette && action.isAvailable(in: board.mode) && (count > 0 || !action.needsChat) {
            if action == .rebrief && !briefs.isEnabled { continue }
            let title = paletteTitle(action, count: count)
            if let score = BoardAction.score(query, title) {
                commands.append((score, order, .action(action, title: title)))
            }
        }
        var items = commands.sorted { ($0.score, $0.order) < ($1.score, $1.order) }.map(\.item)
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return items }
        let projects = layout.projects
        let scopes = projects.enumerated().compactMap { index, section -> (Int, Int, BoardPaletteItem)? in
            guard let score = BoardAction.score(query, section.title) else { return nil }
            return (score, index, .project(id: section.id, title: section.title))
        }
        items += scopes.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map { $0.2 }
        var chats: [(score: Int, order: Int, item: BoardPaletteItem)] = []
        for project in projects {
            for row in project.rows {
                let copy = cardCopy(for: row)
                let name = [row.session.title, project.title, row.session.source.name, row.session.detail,
                            row.session.repository ?? ""].joined(separator: " ")
                // Fuzzy matching the whole update picks up unrelated chats before exact history hits.
                let titleScore = BoardAction.score(query, copy.title) ?? BoardAction.score(query, row.session.title)
                let updateScore = copy.update?.localizedCaseInsensitiveContains(query) == true ? 4 : nil
                if let score = titleScore ?? updateScore ?? BoardAction.score(query, name).map({ $0 + 4 }) {
                    let item = BoardPaletteItem.chat(row, column: BoardColumn(SessionGroup(row)), title: copy.title)
                    chats.append((score, chats.count, item))
                }
            }
        }
        items += chats.sorted { ($0.score, $0.order) < ($1.score, $1.order) }.map(\.item)
        if board.palette?.query == query {
            items += store.historyMatches(in: .board).map { .chat($0, column: nil, title: $0.session.title) }
        }
        return items
    }

    func runPalette(_ item: BoardPaletteItem, openChat: Bool = false) {
        switch item {
        case .action(let action, _):
            board.palette = nil
            perform(action)
        case .project(let id, _):
            board.palette = nil
            selectProject(id)
        case .chat(let row, let column, _):
            guard let column, !openChat else {
                onOpen?(row.session)
                board.palette = nil
                return
            }
            board.palette = nil
            if board.mode == .zoom {
                if !visibleRows.contains(where: { $0.id == row.id }) {
                    board.only = nil
                    board.filter = nil
                    board.typing = false
                }
                focus(row.id)
                scroll(.reveal)
                return
            }
            let selected = layout.selectedProject
            if let selected, !selected.rows.contains(where: { $0.id == row.id }) {
                selectProject(layout.projects.first { $0.rows.contains { $0.id == row.id } }?.id)
            }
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
            if board.mode == .zoom {
                let rows = visibleRows
                focus((action == .columnTop ? rows.first : rows.last)?.id)
                return
            }
            guard let (lanes, column, _) = focusIndex else { focusFirst(); return }
            let rows = lanes[column].rows
            focus((action == .columnTop ? rows.first : rows.last)?.id)
        case .nextAttention: nextAttention()
        case .previousProject: stepProject(-1)
        case .nextProject: stepProject(1)
        case .allProjects: selectProject(nil)
        case .goWorking, .goNeedsYou, .goReview, .goIdle:
            guard let column = action.column else { return }
            if board.mode == .zoom {
                let rows = visibleRows.filter { SessionGroup($0) == column.group }
                if let first = rows.first { focus(first.id) } else { onReport?("No chats in \(column.title)") }
                return
            }
            board.hidden.remove(column)
            let cards = lanes.first { $0.column == column }?.rows ?? []
            if let first = column == .review ? (cards.first(where: \.needsReview) ?? cards.first) : cards.first {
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
            board.marked = Set(visibleRows.map(\.id))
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
            if board.mode == .zoom {
                guard let id = model.selectedID else { focusFirst(); return }
                board.ownDepth[id] = board.depth(of: id) == .all ? .verdict : .all
                scroll(.reveal)
                return
            }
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
            else if board.mode == .zoom, !board.ownDepth.isEmpty { board.ownDepth = [:]; scroll(.reveal) }
            else if model.selectedID != nil { focus(nil) }
        case .toggleWorking, .toggleNeedsYou, .toggleReview, .toggleIdle:
            guard let column = action.column else { return }
            toggle(column)
        case .switchMode: switchMode(to: board.mode == .zoom ? .columns : .zoom)
        case .goProject: break // The key says which: see `handleKey`.
        case .deeper: setDepth(board.depth.stepped(1))
        case .shallower: setDepth(board.depth.stepped(-1))
        case .onlyWaiting: show(only: .needsYou)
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
        pruneMarks()
        if model.selectedID != nil, focusedRow == nil { focusFirst() }
        onReport?("Hid \(column.title). ⇧\(column.rawValue + 1) shows it again")
    }

    /// N: the next chat that asks something of you, a question first, then an unread reply.
    private func nextAttention() {
        if board.mode == .zoom {
            let chats = zoomList().chats
            let waiting = (chats.filter(\.needsYou) + chats.filter { !$0.needsYou && $0.isUnread }).map(\.id)
            guard !waiting.isEmpty else { onReport?("Nothing needs you"); return }
            focus(waiting[waiting.firstIndex { $0 == model.selectedID }.map { ($0 + 1) % waiting.count } ?? 0])
            return
        }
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
            lines += [brief.headline, "Story: \(brief.story)"]
            if !brief.now.isEmpty { lines.append("Now: \(brief.now)") }
            lines.append("So what: \(brief.soWhat)")
            for point in brief.notes?.watch ?? [] { lines.append("\(point.stuck ? "Needs you" : "Look out for"): \(point.detail)") }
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
        guard let action = BoardAction.action(for: press, chord: nil, mode: board.mode) else {
            // Plain keys that do nothing are kept from the window, which would beep; ⌘ keys go to the menus.
            return !press.command && !press.control
        }
        if event.isARepeat, !Self.repeatable.contains(action) { return true }
        if action == .goProject {
            let projects = layout.projects
            if let number = Int(press.letter), projects.indices.contains(number - 1) { jump(to: projects[number - 1].id) }
            return true
        }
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
            if focusedRow == nil { focusFirst() }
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
        pruneMarks()
        if focusedRow == nil, board.filter != nil { focusFirst() }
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

    /// The window as small as it gets, or in the other appearance, for pictures. Nil puts it back.
    func setTestLook(size: NSSize?, dark: Bool) {
        window?.appearance = dark ? NSAppearance(named: .darkAqua) : nil
        window?.setContentSize(size ?? NSSize(width: 1320, height: 820))
    }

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
        let layout = controller.layout
        let zooming = board.mode == .zoom
        let list = zooming ? controller.zoomList(layout) : ZoomList()
        let statuses = zooming ? controller.statuses(layout) : [:]
        let visible = layout.lanes.filter { !board.hidden.contains($0.column) }
        let rows = zooming ? list.chats.map(\.row) : visible.flatMap(\.rows)
        let focused = rows.first { $0.id == model.selectedID }
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(spacing: 0) {
                topBar(shown: rows.count, statuses: statuses.values.flatMap { $0 })
                Rectangle().fill(colors.divider).frame(height: 1)
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        projectList(layout, leads: statuses.compactMapValues { $0.min { $0.rawValue < $1.rawValue } })
                            // Zoom's list has icons and numbers beside the names.
                            .frame(width: (geometry.size.width < 1050 ? 152 : 164) + (zooming ? 16 : 0))
                        Rectangle().fill(colors.divider).frame(width: 1)
                        if zooming {
                            ZoomView(controller: controller, list: list, board: board,
                                     selectedID: model.selectedID, briefed: briefs.isEnabled, colors: colors, now: context.date)
                        } else {
                            columns(visible, showsProjectNames: layout.selectedProject == nil, now: context.date)
                                .background(colors.dark ? colors.surface : Color(white: 0.974))
                                .onTapGesture { controller.focus(nil) }
                        }
                        if !zooming, board.peek, let focused {
                            Rectangle().fill(colors.divider).frame(width: 1)
                            CockpitDetail(row: focused, evidence: model.evidence[focused.id]?.value,
                                          loading: !model.hasEvidence(focused.session),
                                          transcriptsOn: UserDefaults.standard.bool(forKey: SessionSummaryProvider.preferenceKey),
                                          brief: briefState(focused.session),
                                          isFavorite: store.isPinned(focused.id), page: model.detailPage,
                                          colors: colors, now: context.date, open: { controller.perform(.open) })
                                .id(focused.id)
                                .frame(width: min(380, max(280, geometry.size.width * 0.24)))
                                .frame(maxHeight: .infinity)
                                .background(colors.surface)
                        }
                    }
                    .overlay(alignment: .bottom) { bottomStack.padding(.bottom, 12) }
                }
                Rectangle().fill(colors.divider).frame(height: 1)
                if zooming { zoomKeyBar(list) } else { keyBar }
            }
        }
        .background(colors.surface)
        .overlay {
            if let palette = board.palette {
                BoardPaletteView(palette: palette, mode: board.mode, items: controller.paletteItems(palette.query),
                                 context: paletteContext, colors: colors, searching: store.searchingHistory(in: .board),
                                 run: { controller.runPalette($0) }, close: { board.palette = nil })
            } else if board.showsHelp {
                BoardHelpView(mode: board.mode, colors: colors, close: { board.showsHelp = false })
            }
        }
    }

    private var paletteContext: String? {
        let targets = controller.targets
        if targets.count > 1 { return "\(targets.count) chats" }
        return targets.first.map { controller.cardCopy(for: $0).title }
    }

    // MARK: Top bar

    private func topBar(shown: Int, statuses: [ZoomStatus]) -> some View {
        HStack(spacing: 12) {
            Text("Board")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(colors.primary)
            modePicker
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
            } else if board.mode == .columns {
                barButton("Filter", key: "/", help: "Filter chats (/)") { controller.perform(.filter) }
            }
            if board.mode == .columns, !board.hidden.isEmpty {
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
            if board.mode == .zoom {
                ZoomStatusBar(statuses: statuses, only: board.only, colors: colors) { controller.show(only: $0) }
                ZoomDepthPicker(depth: board.depth, colors: colors) { controller.setDepth($0) }
            } else {
                barButton("Commands", key: "⌘K", help: "Command palette (⌘K)") { controller.perform(.palette) }
                barButton("Shortcuts", key: "?", help: "Keyboard shortcuts (?)") { controller.perform(.help) }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach([BoardMode.zoom, .columns], id: \.self) { mode in
                let on = board.mode == mode
                Button { controller.switchMode(to: mode) } label: {
                    Text(mode.title)
                        .font(.system(size: 12, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? colors.primary : colors.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(on ? (colors.dark ? colors.divider : Color.white) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            KeyCap(key: "V", colors: colors).padding(.leading, 3).padding(.trailing, 4)
        }
        .padding(2)
        .background(colors.inset, in: RoundedRectangle(cornerRadius: 7))
        .fixedSize()
        .help("Switch between List and Columns (V)")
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

    private var keyBar: some View {
        HStack(spacing: 18) {
            hint("←↑↓→", "Move")
            hint("N", "Next attention")
            hint("↵", "Open chat")
            Spacer(minLength: 0)
            barButton(board.peek ? "Hide detail" : "Show detail", key: "Space", help: "Toggle chat detail (Space)") {
                controller.perform(.peek)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 36)
    }

    private func zoomKeyBar(_ list: ZoomList) -> some View {
        HStack(spacing: 18) {
            hint("Space", "Read here")
            hint("↵", "Open chat")
            hint("E", "Archive")
            Spacer(minLength: 0)
            if let status = zoomStatus(list) {
                Text(status).font(.system(size: 11.5)).foregroundStyle(colors.secondary).lineLimit(1)
            }
            HStack(spacing: 4) {
                barButton("Filter", key: "/", help: "Filter chats (/)") { controller.perform(.filter) }
                barButton("All keys", key: "?", help: "Keyboard shortcuts (?)") { controller.perform(.help) }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 36)
    }

    /// Why some chats show their own summary and no verdict yet.
    private func zoomStatus(_ list: ZoomList) -> String? {
        guard briefs.isEnabled else { return nil }
        if let problem = briefs.problem { return "Codex can’t write verdicts now: \(problem)" }
        let left = list.chats.filter { chat in
            let session = chat.row.session
            return briefs.updating.contains(session.id) || (chat.notes == nil && session.status != .working
                && session.status != .unknown && session.detail != Session.linkDetail && !briefs.isCurrent(session))
        }.count
        return left == 0 ? nil : left == 1 ? "Codex is reading 1 chat" : "Codex is reading \(left) chats"
    }

    /// In Zoom the list always holds every project: a click goes to one, a dot says that it waits for you,
    /// and the project of the chat you are on is lit.
    private func zoomProjectButton(_ project: CockpitSection, number: Int, selected: Bool, lead: ZoomStatus) -> some View {
        Button { controller.selectProject(project.id) } label: {
            HStack(spacing: 8) {
                ZoomStatusIcon(status: lead, size: 13, colors: colors)
                Text(project.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? colors.primary : colors.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if number <= 9 {
                    Text("\(number)").font(.system(size: 11)).monospacedDigit().foregroundStyle(colors.tertiary).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(selected ? colors.divider.opacity(0.7) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(project.title)
        .accessibilityValue(lead.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(project.isFallback ? "\(project.title) chats without a project" : project.title)
    }

    private func projectList(_ layout: BoardLayout, leads: [String: ZoomStatus]) -> some View {
        let selected = board.mode == .zoom ? controller.zoomProject(layout)?.id : layout.selectedProject?.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Projects")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if board.mode == .columns {
                    KeyCap(key: "[", colors: colors)
                    KeyCap(key: "]", colors: colors)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .help(board.mode == .zoom ? "Press a project’s number to go to it" : "Use [ and ] to switch projects")
            if board.mode == .columns {
                projectButton(nil, selected: layout.selectedProject == nil,
                              count: layout.projects.reduce(0) { $0 + $1.rows.count })
                    .padding(.horizontal, 8)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(layout.projects.enumerated()), id: \.element.id) { index, project in
                            Group {
                                if board.mode == .zoom {
                                    zoomProjectButton(project, number: index + 1, selected: selected == project.id,
                                                      lead: leads[project.id] ?? .seen)
                                } else {
                                    projectButton(project, selected: selected == project.id, count: project.rows.count)
                                }
                            }
                            .id(project.id)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .onChange(of: selected, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
        .padding(.top, 5)
        .background(colors.inset)
    }

    private func projectButton(_ project: CockpitSection?, selected: Bool, count: Int) -> some View {
        Button { controller.selectProject(project?.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let project {
                        GroupGlyph(group: project.lead, colors: colors)
                    }
                    Text(project?.title ?? "All projects")
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? colors.accent : colors.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(count)").font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(colors.secondary)
                    if project == nil { KeyCap(key: "0", colors: colors) }
                }
                if let counts = project?.counts, !counts.isEmpty {
                    Text(counts)
                        .font(.system(size: 10.5))
                        .foregroundStyle(colors.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(minHeight: 30)
            .background(selected ? colors.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(project?.title ?? "All projects")
        .accessibilityValue([count == 1 ? "1 chat" : "\(count) chats", project?.counts].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(project.map { $0.isFallback ? "\($0.title) chats without a project" : $0.title } ?? "Show all projects (0)")
    }

    // MARK: Columns

    /// The columns share the width down to 190 points each; past that they scroll sideways, keeping the
    /// one in focus in view.
    private func columns(_ lanes: [BoardLane], showsProjectNames: Bool, now: Date) -> some View {
        let focusedColumn = lanes.first { $0.rows.contains { $0.id == model.selectedID } }?.column
        return GeometryReader { geometry in
            let count = CGFloat(max(1, lanes.count))
            let room = geometry.size.width - 28 - 12 * (count - 1)
            let width = max(190, room / count)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: width * count > room + 1) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(lanes) { lane in
                            column(lane, showsProjectNames: showsProjectNames, now: now)
                                .frame(width: width)
                                .id(lane.column)
                        }
                    }
                    .padding(14)
                    .frame(height: geometry.size.height)
                }
                .onChange(of: focusedColumn, initial: true) { _, column in
                    if let column { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(column) } }
                }
            }
        }
    }

    private func column(_ lane: BoardLane, showsProjectNames: Bool, now: Date) -> some View {
        let tint = GroupGlyph.tint(lane.column.group, colors)
        let unread = lane.column == .review ? lane.rows.filter(\.needsReview).count : lane.rows.count
        let selection = lane.projects.first { $0.rows.contains { $0.id == model.selectedID } }.flatMap { project in
            model.selectedID.map { project.id + "/" + $0 }
        }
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
                Button { controller.perform(lane.column.goAction) } label: {
                    KeyCap(key: lane.column.goAction.keys[0][0], colors: colors)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(lane.column.goAction.title)
                .help("\(lane.column.goAction.title) (\(lane.column.goAction.keys[0][0]))")
            }
            .padding(.horizontal, 4)
            .frame(height: 38)
            .help("⇧\(lane.column.rawValue + 1) hides \(lane.column.title)")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 7) {
                        if lane.rows.isEmpty {
                            Text(board.filter == nil ? lane.column.emptyText : "No matches.")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                                .padding(.top, 4)
                        }
                        ForEach(lane.projects) { project in
                            if showsProjectNames {
                                Text(project.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(colors.secondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                                    .padding(.top, project.id == lane.projects.first?.id ? 3 : 10)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(project.rows) { row in
                                card(row, now: now)
                                    .id(project.id + "/" + row.id)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 10)
                }
                .onChange(of: selection, initial: true) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func card(_ row: SessionRow, now: Date) -> some View {
        BoardCard(row: row, copy: controller.cardCopy(for: row),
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
                            KeyCap(key: column.goAction.keys[1][1], colors: colors, prominent: true)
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

/// The column supplies the status. Each card adds the conversation subject and one concrete update.
struct BoardCard: View {
    let row: SessionRow
    let copy: BoardCardCopy
    let focused: Bool
    let marked: Bool
    let colors: OverlayColors
    let now: Date

    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 5) {
            Text(copy.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let update = copy.update {
                Text(update)
                    .font(.system(size: 12))
                    .foregroundStyle(row.session.status == .needsInput ? colors.input : colors.secondary)
                    .lineSpacing(1)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            metadata.padding(.top, 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background {
            shape.fill(colors.dark ? colors.inset : Color.white)
                .shadow(color: .black.opacity(colors.dark ? 0.14 : 0.045), radius: 1, y: 1)
            if marked || focused {
                shape.fill(colors.accent.opacity(marked ? 0.10 : 0.045))
            }
        }
        .overlay {
            shape.strokeBorder(border, lineWidth: focused ? 1.5 : 1)
        }
        .contentShape(shape)
        .onHover { hovered = $0 }
        .help([row.session.title, copy.update, row.stateTitle, row.session.source.name, row.timestampDescription]
            .compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(copy.title)
        .accessibilityValue([row.stateTitle, copy.update, row.session.source.name, row.timestampDescription,
                              marked ? "Marked" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(focused || marked ? .isSelected : [])
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            SourceAppIcon(source: row.session.source, size: 13)
            if row.session.status == .unknown || row.isStale {
                Text(row.stateTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(colors.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if marked {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.accent)
            } else if (row.session.status == .ready && row.needsReview) || row.showsUnreadDot {
                Circle().fill(colors.accent).frame(width: 5, height: 5)
            }
            if let timestamp = row.timestamp {
                RowTimestamp(date: timestamp, now: now, colors: colors)
            }
        }
    }

    private var border: Color {
        if focused { return colors.accent }
        if marked { return colors.accent.opacity(0.55) }
        if hovered { return colors.secondary.opacity(0.45) }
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
    let mode: BoardMode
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
                Text(palette.query.isEmpty ? "Find commands, projects, or chats…" : palette.query)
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
                            Text(searching ? "Searching history…" : "No matches.")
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
                if items.indices.contains(palette.index), case .chat(_, nil, _) = items[palette.index] {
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
                BoardKeys(keys: Array(action.keys(in: mode).prefix(1)), colors: colors)
            case let .project(_, title):
                Image(systemName: "folder").foregroundStyle(colors.secondary)
                Text(title).font(.system(size: 13)).foregroundStyle(colors.primary).lineLimit(1)
                Spacer(minLength: 12)
                Text("Project").font(.system(size: 11)).foregroundStyle(colors.secondary)
            case let .chat(row, column, title):
                SourceAppIcon(source: row.session.source, size: 14)
                Text(title).font(.system(size: 13)).foregroundStyle(colors.primary).lineLimit(1)
                    .help(row.session.title)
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
    let mode: BoardMode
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
            ForEach(BoardAction.allCases.filter { $0.group == group && $0.isAvailable(in: mode) }) { action in
                HStack(spacing: 10) {
                    Text(action.title(in: mode)).font(.system(size: 12.5)).foregroundStyle(colors.body)
                    Spacer(minLength: 10)
                    BoardKeys(keys: action.keys(in: mode), colors: colors)
                }
                .frame(height: 22)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
