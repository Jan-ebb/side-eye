import Foundation
import Combine

enum SessionFilter: CaseIterable, Hashable {
    case all, favorites, needsInput, toReview, later, archive
    /// Not chats: how much of its quota each agent app has used.
    case usage

    // Needs you and Review are groups inside the Inbox rather than tabs. The filters stay for
    // the counts the pill and nudges use.
    static let tabs: [SessionFilter] = [.all, .favorites, .later, .usage]

    var label: String {
        switch self {
        case .all: "Inbox"
        case .favorites: "Favorites"
        case .needsInput: "Needs you"
        case .toReview: "Review"
        case .later: "Later"
        case .archive: "Archive"
        case .usage: "Usage"
        }
    }

    fileprivate func includes(_ row: SessionRow) -> Bool {
        switch self {
        case .all: true
        case .needsInput: row.session.status == .needsInput
        case .toReview: row.session.status == .ready && row.needsReview
        case .favorites, .later, .archive, .usage: false
        }
    }
}

/// Where a chat sits in the Inbox. Groups follow what the agent is doing, never whether you
/// have read it, so opening a chat changes how its row looks but not where it is.
enum SessionGroup: Int, CaseIterable, Hashable {
    case needsInput, finished, working, quiet

    init(_ row: SessionRow) {
        switch row.session.status {
        case .needsInput: self = .needsInput
        // A reply stays under Review after you read it, until you archive it.
        case .ready: self = .finished
        case .working: self = .working
        case .idle, .unknown: self = .quiet
        }
    }

    var label: String {
        switch self {
        case .needsInput: "Needs you"
        case .finished: "Review"
        case .working: "Working"
        case .quiet: "Idle"
        }
    }

    var headerID: String { "group-\(rawValue)" }
}

struct RowSection: Equatable {
    let group: SessionGroup?
    let rows: [SessionRow]
    let total: Int
    /// Replies in this group that you have already read. They stay listed but are not counted.
    var read = 0
}

enum SidebarItem: Identifiable, Equatable {
    case allClear
    /// `count` is what still asks something of you; `read` is how many read replies sit below it.
    case header(SessionGroup, count: Int, read: Int)
    case row(SessionRow, position: Int)

    var id: String {
        switch self {
        case .allClear: "all-clear"
        case .header(let group, _, _): group.headerID
        case .row(let row, _): row.id
        }
    }
}

@MainActor
final class SessionStore: ObservableObject {
    nonisolated static let automationRunsPreferenceKey = "showsAutomationRuns"
    nonisolated static let subchatsPreferenceKey = "showsSubchats"
    private static let briefingPreferenceKey = "sidebarUsesBriefing"
    private static let pinnedPreferenceKey = "pinnedSessionIDs"
    private static let completionOverridesKey = "completionNudgeOverrides"
    static let maxPins = 30
    static let maxArchived = 500
    private static let staleAge: TimeInterval = 8 * 60 * 60
    private static let historyRetention: TimeInterval = 90 * 24 * 60 * 60
    @Published private(set) var rows: [SessionRow] = []
    @Published private var laterRows: [SessionRow] = []
    @Published private var archiveRows: [SessionRow] = []
    @Published private(set) var favoriteRows: [SessionRow] = []
    @Published private(set) var hiddenCount = 0
    @Published private(set) var isLoading = true
    @Published var keyboardMode = false
    /// The row the keys and the bar under the list act on. Moving it any other way than with ⇧↑ and ⇧↓
    /// drops the marks.
    @Published var selectedID: String? {
        didSet { if !extendingMarks, selectedID != oldValue { clearMarks() } }
    }
    /// Chats marked together with ⇧↑ and ⇧↓ or a Shift-click, in list order, so that one key archives
    /// or moves all of them. Empty unless at least two are marked.
    @Published private(set) var markedIDs: [String] = []
    /// Where the run of marks began. The marks are always the rows from here to the selected one.
    private var markAnchor: String?
    private var extendingMarks = false
    @Published var notice: String?
    @Published var noticeOffersUndo = false
    @Published private var searchQuery: String?
    @Published private(set) var filter: SessionFilter = .all
    @Published private(set) var showsAllSummaries: Bool
    /// True while the summary model is not on this Mac. With previews on, the sidebar then says so and
    /// points to Settings, until the person hides that note.
    @Published var summaryModelMissing = false
    @Published private(set) var summaryNoteHidden = false
    /// A newer release of Side Eye, once the daily check has found one. The sidebar offers it in a
    /// note until the person hides the note for that version.
    @Published var update: UpdateOffer?
    @Published private(set) var hiddenUpdate: String?
    /// Favorites, in the order they were added. They stay in their groups in the Inbox and have their own tab.
    @Published private(set) var pinnedIDs: [String]
    @Published private var completionOverrides: [String: Bool]
    @Published private(set) var showsAutomationRuns: Bool
    @Published private(set) var showsSubchats: Bool
    @Published var numberEntry: String? {
        didSet { if numberEntry != nil { clearMarks() } }
    }
    /// The ⌘K palette while it is open.
    @Published var palette: PaletteState? {
        didSet {
            if palette?.query != oldValue?.query || palette?.choosingLater != oldValue?.choosingLater {
                searchSidebarHistory()
            }
        }
    }
    @Published private(set) var grokMainOnly = false
    @Published private(set) var mainGrokIDs: Set<String> = []
    /// While only main agents are shown, an agent created later is shown too until you uncheck it.
    @Published private(set) var includesNewGrokAgents = true
    /// Every Grok Bot agent that can be marked as a main agent, by name.
    @Published private(set) var availableGrokAgents: [GrokAgent] = []

    var onAttention: (([Session]) -> Void)?
    var onRowsChanged: (() -> Void)?
    var query: String { searchQuery ?? "" }
    var isSearching: Bool { searchQuery != nil }
    var missingArchiveCount: Int { max(0, hiddenCount - archiveRows.count) }
    private var activeRows: [SessionRow] { laterRows.isEmpty ? rows : rows.filter { !isDeferred($0.id) } }
    var attentionCount: Int { activeRows.lazy.filter(Self.needsAction).count }
    /// Every chat the cockpit lists: all that is active, idle ones included, but not those inactive for
    /// eight hours, which would bury the current work.
    var cockpitRows: [SessionRow] { activeRows.filter { !$0.isStale } }
    /// When a working chat started its turn: a steady order while it reports activity every few seconds.
    func workingStart(_ id: String) -> Date? { workingSince[id] }
    /// How many chats the Inbox lists: everything active except idle chats, which it leaves out.
    var inboxCount: Int { activeRows.lazy.filter { SessionGroup($0) != .quiet }.count }
    func count(for filter: SessionFilter) -> Int {
        if filter == .later { return laterRows.count }
        if filter == .archive { return archiveRows.count }
        if filter == .favorites { return favoriteRows.count }
        if filter == .usage { return 0 }
        return activeRows.lazy.filter(filter.includes).count
    }

    /// The Inbox groups its rows by what they ask of you and leaves out idle chats. Favorites, Later
    /// and search results are flat lists, where each row carries its own status icon; search, ⌘K and
    /// Favorites still find idle chats, and new activity brings them back.
    var groupsRows: Bool { filter == .all && !isSearching }

    var sections: [RowSection] {
        var visible = matchingRows
        guard groupsRows else {
            if isSearching {
                // Best match first, as in ⌘K. Ties follow the list's own order: the Inbox's groups, or
                // the order Favorites, Later and Archive already have.
                let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                let inbox = filter == .all
                let scored = visible.enumerated().map { (score: Self.matchScore($0.element.session.title, terms: terms),
                                                         offset: $0.offset, row: $0.element) }
                visible = scored.sorted { a, b in
                    if a.score != b.score { return a.score < b.score }
                    guard inbox else { return a.offset < b.offset }
                    let first = SessionGroup(a.row), second = SessionGroup(b.row)
                    if first != second { return first.rawValue < second.rawValue }
                    return order(within: first)(a.row, b.row)
                }.map(\.row)
                visible += archivedMatches(terms: terms)
                if inbox, !terms.isEmpty { visible += historyMatches(in: .sidebar) }
            } else if filter == .later {
                // Soonest back first; chats with no time come last, most recently saved first.
                let dated: [(SessionRow, Date)] = visible.compactMap { row in returnDate(for: row.id).map { (row, $0) } }
                let timed = dated.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.id < $1.0.id }.map(\.0)
                visible = timed + visible.filter { returnDate(for: $0.id) == nil }
            } else if filter != .archive, filter != .favorites, let nextAction = visible.indices.lazy
                // Favorites keep the order you added them in, so their numbers never change.
                .filter({ Self.needsAction(visible[$0]) })
                .min(by: { Self.actionFirst(visible[$0], visible[$1]) }), nextAction > 0 {
                let row = visible.remove(at: nextAction)
                visible.insert(row, at: 0)
            }
            return visible.isEmpty ? [] : [RowSection(group: nil, rows: visible, total: visible.count)]
        }
        var sections: [RowSection] = []
        let grouped = Dictionary(grouping: visible, by: SessionGroup.init)
        for group in SessionGroup.allCases {
            guard let members = grouped[group], !members.isEmpty, group != .quiet else { continue }
            let ordered = members.sorted(by: order(within: group))
            sections.append(RowSection(group: group, rows: ordered, total: ordered.count,
                                       read: ordered.lazy.filter(Self.isReadReply).count))
        }
        return sections
    }

    var shownRows: [SessionRow] { sections.flatMap(\.rows) }

    /// What ↑ and ↓ step through.
    var navigableIDs: [String] { shownRows.map(\.id) }

    /// The list as drawn: an all-clear line when nothing needs you, group headers and numbered rows.
    var sidebarItems: [SidebarItem] {
        let sections = self.sections
        var items: [SidebarItem] = []
        if filter == .all, !isSearching, numberEntry == nil, !sections.isEmpty,
           !matchingRows.contains(where: Self.needsAction) {
            items.append(.allClear)
        }
        var position = 0
        for section in sections {
            if let group = section.group {
                items.append(.header(group, count: section.total - section.read, read: section.read))
            }
            for row in section.rows {
                position += 1
                items.append(.row(row, position: position))
            }
        }
        return items
    }

    /// Moves the selection to the first row of the next or previous group. Returns false at either end.
    @discardableResult
    func selectGroup(forward: Bool) -> Bool {
        guard groupsRows else { return false }
        let anchors: [(members: Set<String>, target: String)] = sections.compactMap { section in
            var members = Set(section.rows.map(\.id))
            if let group = section.group { members.insert(group.headerID) }
            guard let target = section.rows.first?.id else { return nil }
            return (members, target)
        }
        guard !anchors.isEmpty else { return false }
        let target: Int
        if let current = anchors.firstIndex(where: { $0.members.contains(selectedID ?? "") }) {
            target = current + (forward ? 1 : -1)
        } else {
            target = forward ? 0 : anchors.count - 1
        }
        guard anchors.indices.contains(target) else { return false }
        selectedID = anchors[target].target
        return true
    }

    func isPinned(_ id: String) -> Bool { pinnedIDs.contains(id) }

    /// Stars a chat or removes its star. The chat stays where it is in the Inbox and stays in
    /// Favorites until you remove it, even after you archive it. Returns nil when Favorites is full.
    @discardableResult
    func togglePin(_ session: Session) -> Bool? {
        var favorites = history.favorites ?? [:]
        if let index = pinnedIDs.firstIndex(of: session.id) {
            pinnedIDs.remove(at: index)
            favorites[session.id] = nil
        } else {
            guard pinnedIDs.count < Self.maxPins else { return nil }
            pinnedIDs.append(session.id)
            favorites[session.id] = Self.snapshot(of: latest[session.id] ?? session)
        }
        history.favorites = favorites.isEmpty ? nil : favorites
        persist()
        defaults?.set(pinnedIDs, forKey: Self.pinnedPreferenceKey)
        let before = favoriteRows
        rebuild()
        if favoriteRows == before {
            syncSelection()
            onRowsChanged?()
        }
        return pinnedIDs.contains(session.id)
    }

    var canUndo: Bool { lastChange != nil }

    private var matchingRows: [SessionRow] {
        let scoped: [SessionRow]
        switch filter {
        case .all: scoped = query.allSatisfy(\.isWhitespace) ? activeRows : searchableRows
        case .favorites: scoped = favoriteRows
        case .needsInput, .toReview: scoped = activeRows.filter(filter.includes)
        case .later: scoped = laterRows
        case .archive: scoped = archiveRows
        case .usage: scoped = []
        }
        return matching(scoped)
    }

    /// The rows the search finds among the given ones: every word typed has to be in a row's title,
    /// app, place, status or summary.
    private func matching(_ scoped: [SessionRow], query: String? = nil) -> [SessionRow] {
        let terms = (query ?? self.query).split(whereSeparator: \.isWhitespace)
        if terms.isEmpty { return scoped }
        return scoped.filter { row in
            let text = [row.session.title, row.session.source.name, row.session.detail, row.statusLabel,
                        row.needsReview ? "Unread" : "", row.isStale ? "Stale" : "", row.session.stateSummary ?? "",
                        isArchived(row.id) ? "Archived" : "", isDeferred(row.id) ? "Later" : "", row.session.repository ?? ""]
                .joined(separator: " ")
            return terms.allSatisfy { text.localizedStandardContains(String($0)) }
        }
    }

    /// Whether a chat is in the Archive.
    func isArchived(_ id: String) -> Bool { history.dismissed[id] != nil }

    /// A search from the Inbox looks through the Archive too, so that "search" means every chat Side
    /// Eye knows. Only once something is typed: an empty search still lists the Inbox alone. Other
    /// tabs search their own list.
    private var archivedMatches: [SessionRow] {
        guard isSearching, filter == .all, !query.allSatisfy(\.isWhitespace) else { return [] }
        return matching(searchableArchive)
    }

    /// Those chats in the order a search lists them: best match first, then the one archived last.
    private func archivedMatches(terms: [String]) -> [SessionRow] {
        let scored: [(score: Int, offset: Int, row: SessionRow)] = archivedMatches.enumerated().map { item in
            (score: Self.matchScore(item.element.session.title, terms: terms), offset: item.offset, row: item.element)
        }
        return scored.sorted { a, b in a.score != b.score ? a.score < b.score : a.offset < b.offset }.map(\.row)
    }

    // MARK: Searching local chat history

    /// The board can have a palette open at the same time as the sidebar or cockpit. Share the
    /// catalog, but never let one window's typing replace the matches in another.
    struct HistoryResults {
        let query: String
        let rows: [SessionRow]?
    }

    var chatHistory: ChatHistory?
    @Published private(set) var historyResults: [ChatHistory.Place: HistoryResults] = [:] {
        didSet { mergedHistory.removeAll() }
    }
    // Layout, keyboard navigation and drawing all request the same list. Merge a broad query once
    // until either the provider matches or the live and saved rows change.
    private var mergedHistory: [ChatHistory.Place: [SessionRow]] = [:]
    private var historyTasks: [ChatHistory.Place: Task<Void, Never>] = [:]

    func searchingHistory(in place: ChatHistory.Place) -> Bool {
        historyTasks[place] != nil
    }

    private func searchSidebarHistory() {
        if let palette {
            searchHistory(palette.choosingLater ? nil : palette.query, in: .sidebar)
        } else {
            searchHistory(filter == .all ? searchQuery : nil, in: .sidebar)
        }
    }

    func searchHistory(_ query: String?, in place: ChatHistory.Place, refresh: Bool = false) {
        let text = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let chatHistory, !text.isEmpty else {
            historyTasks.removeValue(forKey: place)?.cancel()
            if historyResults[place] != nil { historyResults[place] = nil }
            return
        }
        guard refresh || historyResults[place]?.query != text else { return }
        historyTasks[place]?.cancel()
        let scope = ChatHistory.Scope(sources: Set(Source.allCases.filter { $0.isEnabled(in: defaults) }),
                                      automationRuns: showsAutomationRuns, subchats: showsSubchats)
        historyResults[place] = HistoryResults(query: text, rows: nil)
        historyTasks[place] = Task { [weak self] in
            let matches = await chatHistory.matches(text, in: scope)
            guard let self, !Task.isCancelled else { return }
            self.historyTasks[place] = nil
            self.historyResults[place] = HistoryResults(query: text, rows: matches)
            if place == .sidebar {
                // Existing matches stay first, including a selection made while the files were read.
                if self.isSearching { self.syncSelection() }
                self.onRowsChanged?()
            }
        }
    }

    private func refreshSearches() {
        for (place, result) in historyResults {
            searchHistory(result.query, in: place, refresh: true)
        }
        if isSearching { syncSelection() }
        if historyResults[.sidebar] != nil { onRowsChanged?() }
    }

    /// Live and saved rows win over provider history, even if a chat changed title since the read.
    /// Reconcile at display time so a new scan can replace a result without another disk read.
    func historyMatches(in place: ChatHistory.Place) -> [SessionRow] {
        guard let result = historyResults[place] else { return [] }
        if let cached = mergedHistory[place] { return cached }
        let known = searchableRows + searchableArchive
        let seen = Set(known.map(\.id))
        var matches: [SessionRow] = []
        if place != .sidebar {
            // The board and cockpit only list current work. Fill the gap up to the sidebar's scope.
            let current = Set(cockpitRows.map(\.id))
            matches = matching(known.filter { !current.contains($0.id) }, query: result.query).map { row in
                var row = row
                row.isHistorical = true
                return row
            }
        }
        for row in result.rows ?? [] {
            if row.session.source == .grok && grokMainOnly && !mainGrokIDs.contains(row.id) { continue }
            if !seen.contains(row.id) { matches.append(row) }
        }
        mergedHistory[place] = matches
        return matches
    }

    /// A favorite may have outlived both the recent scan and its provider's local history.
    var searchableRows: [SessionRow] {
        guard !favoriteRows.isEmpty else { return rows }
        let known = Set(rows.map(\.id))
        return rows + favoriteRows.compactMap { row in
            guard !known.contains(row.id), isVisible(row.session) else { return nil }
            var saved = row
            saved.isHistorical = true
            return saved
        }
    }

    var searchableArchive: [SessionRow] { archiveRows.filter { isIncluded($0.session) } }

    /// The chat to act on next: a new input request, then an unread reply, then a pending request.
    /// It is selected when the sidebar opens, wherever it sits in the list.
    var nextActionID: String? {
        guard filter != .later, filter != .archive else { return nil }
        return shownRows.enumerated().filter { _, row in
            !row.isHistorical && Self.needsAction(row) && !isArchived(row.id) && !isDeferred(row.id)
        }.min { lhs, rhs in
            let first = Self.actionPriority(lhs.element)
            let second = Self.actionPriority(rhs.element)
            return first != second ? first < second : lhs.offset < rhs.offset
        }?.element.id
    }

    var latestReplyID: String? {
        matchingRows.lazy.map(\.session).filter { $0.status == .ready }.min { first, second in
            let firstReply = first.completedAt ?? first.updatedAt
            let secondReply = second.completedAt ?? second.updatedAt
            if firstReply != secondReply { return firstReply > secondReply }
            return Self.completionFirst(first, second)
        }?.id
    }

    // MARK: Marking several chats

    /// Marks are for triage, so they exist where Later and Archive do: the Inbox and Later, outside
    /// search, the number picker and the palette.
    var canMark: Bool {
        (filter == .all || filter == .later) && !isSearching && numberEntry == nil && palette == nil
    }

    var hasMarks: Bool { markedIDs.count > 1 }

    /// Moving the pointer over rows selects them unless chats are already marked, numbers are being
    /// typed, or Shift is held to mark a range with a click.
    func allowsHoverSelection(shiftHeld: Bool) -> Bool {
        numberEntry == nil && !hasMarks && !(canMark && shiftHeld)
    }

    /// The marked chats, top to bottom.
    var markedSessions: [Session] {
        guard hasMarks else { return [] }
        let marked = Set(markedIDs)
        return shownRows.filter { marked.contains($0.id) }.map(\.session)
    }

    /// ⇧↑ and ⇧↓: moves the selection one row and marks every row from where the run began to it.
    /// Coming back to the starting row leaves nothing marked.
    func extendMarks(by step: Int) {
        let ids = navigableIDs
        guard canMark, let current = selectedID, let from = ids.firstIndex(of: current) else { return }
        mark(through: max(0, min(ids.count - 1, from + step)), from: from, in: ids)
    }

    /// A Shift-click: marks every row from the selected one, or from where the run began, to this one.
    func extendMarks(to id: String) {
        let ids = navigableIDs
        guard canMark, let to = ids.firstIndex(of: id) else { return }
        mark(through: to, from: selectedID.flatMap(ids.firstIndex(of:)) ?? to, in: ids)
    }

    private func mark(through to: Int, from: Int, in ids: [String]) {
        let anchor = markAnchor.flatMap(ids.firstIndex(of:)) ?? from
        markAnchor = ids[anchor]
        extendingMarks = true
        if selectedID != ids[to] { selectedID = ids[to] }
        extendingMarks = false
        let marked = anchor == to ? [] : Array(ids[min(anchor, to)...max(anchor, to)])
        if markedIDs != marked { markedIDs = marked }
    }

    func clearMarks() {
        markAnchor = nil
        if !markedIDs.isEmpty { markedIDs = [] }
    }

    /// A marked chat that has left the list is no longer marked, and one chat alone is not a set of marks.
    private func pruneMarks() {
        guard !markedIDs.isEmpty else { return }
        let listed = Set(navigableIDs)
        let kept = markedIDs.filter(listed.contains)
        if kept.count < 2 || !canMark { clearMarks() } else if kept != markedIDs { markedIDs = kept }
    }

    func setFilter(_ value: SessionFilter) {
        guard value != filter else { return }
        filter = value
        searchSidebarHistory()
        clearMarks()
        syncSelection(resetNumber: true)
        onRowsChanged?()
    }

    /// What the sidebar says above its list. One note at a time, and a newer release comes first.
    enum Note: Equatable {
        case update(UpdateOffer)
        case summaryModel
    }

    /// Notes belong to the plain list: search, the number picker, the palette and the Archive have no
    /// room for them. The model note shows only where the previews are, which without the model can say
    /// no more than where each chat runs.
    var note: Note? {
        guard palette == nil, numberEntry == nil, !isSearching, filter != .archive else { return nil }
        // An update on its way is shown even where its offer was hidden.
        if let update, update.phase == .installing || update.version.description != hiddenUpdate { return .update(update) }
        if summaryModelMissing && !summaryNoteHidden && showsAllSummaries { return .summaryModel }
        return nil
    }

    var showsSummaryNote: Bool { note == .summaryModel }

    func hideSummaryNote() {
        summaryNoteHidden = true
        defaults?.set(true, forKey: "summaryNoteHidden")
    }

    /// Hides the offer of this version. A later version is offered again.
    func hideUpdateNote() {
        guard let update else { return }
        hiddenUpdate = update.version.description
        defaults?.set(hiddenUpdate, forKey: "updateNoteHiddenVersion")
    }

    /// Brings a hidden offer back, after someone asked for updates themselves.
    func showUpdateNote() {
        guard hiddenUpdate != nil else { return }
        hiddenUpdate = nil
        defaults?.removeObject(forKey: "updateNoteHiddenVersion")
    }

    func setShowsAllSummaries(_ value: Bool) {
        guard value != showsAllSummaries else { return }
        showsAllSummaries = value
        defaults?.set(value, forKey: Self.briefingPreferenceKey)
        onRowsChanged?()
    }

    func setShowsAutomationRuns(_ value: Bool) {
        guard value != showsAutomationRuns else { return }
        showsAutomationRuns = value
        defaults?.set(value, forKey: Self.automationRunsPreferenceKey)
        refreshSearches()
        rebuild()
    }

    func setShowsSubchats(_ value: Bool) {
        guard value != showsSubchats else { return }
        showsSubchats = value
        defaults?.set(value, forKey: Self.subchatsPreferenceKey)
        refreshSearches()
        rebuild()
    }

    func setQuery(_ value: String?) {
        let nextQuery = value.map { String($0.prefix(80)) }
        let changed = nextQuery != searchQuery
        if changed {
            searchQuery = nextQuery
            searchSidebarHistory()
        }
        if nextQuery != nil { clearMarks() }
        syncSelection(resetNumber: changed)
        // Results are ordered best match first, so ↵ should open the top one as you type.
        if changed, let nextQuery, !nextQuery.isEmpty, let top = shownRows.first { selectedID = top.id }
        if changed { onRowsChanged?() }
    }

    static func droppingLastWord(from text: String) -> String {
        var trimmed = Substring(text)
        while trimmed.last?.isWhitespace == true { trimmed = trimmed.dropLast() }
        guard !trimmed.isEmpty else { return "" }
        if let boundary = trimmed.lastIndex(where: { !$0.isLetter && !$0.isNumber }) {
            if boundary == trimmed.index(before: trimmed.endIndex) {
                return String(trimmed.dropLast())
            }
            return String(trimmed[...boundary])
        }
        return ""
    }

    var workingCount: Int { activeRows.lazy.filter { $0.session.status == .working }.count }

    private struct Receipt: Codable, Equatable {
        var status: SessionStatus
        var activityID: String?
        var seenAt: Date
    }

    private struct SavedSession: Codable, Equatable {
        let snapshot: Session
        let deferredAt: Date?
        /// When a chat in Later comes back by itself. Nil keeps it until you move it back or its agent
        /// does something new.
        var until: Date? = nil
        /// The agent was working when the chat went to Later, so only the end of that run brings it back.
        var midRun: Bool? = nil
    }

    private struct History: Codable, Equatable {
        var dismissed: [String: Date] = [:]
        var seen: [String: Receipt] = [:]
        var links: [Session] = []
        var lastOpened: String?
        var completions: [String: Date]?
        var manuallyUnread: Set<String>?
        var savedSessions: [String: SavedSession]?
        /// Snapshots of favorites, so they stay in Favorites after archiving or ageing out of a scan.
        var favorites: [String: Session]?
        /// Chats archived mid-run. They come back when that run ends, not on its progress updates.
        var archivedWhileWorking: Set<String>?
    }

    /// One chat's move into or out of Later, with what it had saved before, for Undo.
    private struct LaterChange {
        let id: String
        let previous: SavedSession?
    }

    private enum LastChange {
        case archive([String])
        case later([LaterChange])
    }

    private let defaults: UserDefaults?
    private var grokRoster: [GrokAgent] = []
    /// Every Grok agent Side Eye has seen in the roster, so a later one can be told apart as new.
    private var knownGrokIDs: Set<String>?
    /// When the last scan arrived. Not published: it changes every few seconds.
    private(set) var lastScan: Date?
    private var history = History()
    private var latest: [String: Session] = [:]
    private var lastChange: LastChange?
    private var missingOnce = Set<String>()
    /// When each working chat started its turn, so Working keeps a steady order while agents report activity.
    private var workingSince: [String: Date] = [:]

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        showsAllSummaries = defaults?.bool(forKey: Self.briefingPreferenceKey) ?? false
        summaryNoteHidden = defaults?.bool(forKey: "summaryNoteHidden") ?? false
        hiddenUpdate = defaults?.string(forKey: "updateNoteHiddenVersion")
        pinnedIDs = defaults?.stringArray(forKey: Self.pinnedPreferenceKey) ?? []
        completionOverrides = defaults?.dictionary(forKey: Self.completionOverridesKey) as? [String: Bool] ?? [:]
        showsAutomationRuns = defaults?.bool(forKey: Self.automationRunsPreferenceKey) ?? false
        showsSubchats = defaults?.bool(forKey: Self.subchatsPreferenceKey) ?? false
        grokMainOnly = defaults?.bool(forKey: "grokMainAgentsOnly") ?? false
        mainGrokIDs = Set(defaults?.stringArray(forKey: "grokMainAgentIDs") ?? [])
        knownGrokIDs = defaults?.stringArray(forKey: "grokKnownAgentIDs").map { Set($0) }
        includesNewGrokAgents = defaults?.object(forKey: "grokIncludeNewAgents") as? Bool ?? true
        if let data = defaults?.data(forKey: "sessionHistory"),
           let decoded = try? JSONDecoder().decode(History.self, from: data) {
            history = decoded
        }
        let now = Date()
        let expiry = now.addingTimeInterval(-Self.historyRetention)
        history.seen = history.seen.filter { $0.value.seenAt >= expiry }
        let recentCompletions = history.completions?.filter { $0.value >= expiry }
        history.completions = recentCompletions?.isEmpty == false ? recentCompletions : nil
        trimArchive(now: now)
        pruneRecoveredSnapshots(in: [:], now: now)
        hiddenCount = history.dismissed.count
        if history.savedSessions != nil || history.favorites != nil { rebuild(now: now) }
    }

    func ingest(_ sessions: [Session], now: Date = Date()) {
        lastScan = now
        var combined: [String: Session] = [:]
        for session in history.links + sessions {
            if let existing = combined[session.id], existing.updatedAt > session.updatedAt { continue }
            combined[session.id] = session
        }

        // Keep sessions through a single scan if a data store is temporarily unavailable.
        let missing = Set(latest.keys).subtracting(combined.keys)
        for id in missing.subtracting(missingOnce) {
            combined[id] = latest[id]
        }
        missingOnce = missing

        let oldHistory = history
        returnActiveChatsFromLater(in: combined)
        var completions = history.completions ?? [:]
        var attention: [Session] = []
        for (id, var session) in combined {
            if let completedAt = session.completedAt, completedAt > (completions[id] ?? .distantPast) {
                completions[id] = completedAt
            }
            session.completedAt = completions[id]
            combined[id] = session
            let before = latest[id]
            let signalChanged = before.map { !$0.hasSameActivity(as: session) } ?? false
            if !session.status.requestsAttention {
                if session.status == .working { history.seen.removeValue(forKey: session.id) }
                continue
            }
            let isNew = before == nil && session.updatedAt >= now.addingTimeInterval(-12)
            if !isLoading, (signalChanged || isNew),
               isAttentionPending(for: session) {
                attention.append(session)
            }
        }

        history.completions = completions.isEmpty ? nil : completions
        // Keep each favorite's snapshot current enough to show and open it once its app stops reporting it.
        if !pinnedIDs.isEmpty {
            var favorites = history.favorites ?? [:]
            for id in pinnedIDs {
                guard let session = combined[id] else { continue }
                let saved = favorites[id]
                if saved == nil || saved?.title != session.title || saved?.route != session.route
                    || saved?.isAgentLaunched != session.isAgentLaunched
                    || session.updatedAt.timeIntervalSince(saved?.updatedAt ?? .distantPast) > 3_600 {
                    favorites[id] = Self.snapshot(of: session)
                }
            }
            history.favorites = favorites.isEmpty ? nil : favorites
        }
        // Like mail, an archived chat comes back when its agent does something new. Cursor projects and
        // long-lived agents reuse one chat, so without this their new work would stay in Archive.
        for (id, archivedAt) in history.dismissed {
            let midRun = history.archivedWhileWorking?.contains(id) == true
            guard let session = combined[id], Self.hasActivity(session, after: archivedAt, midRun: midRun) else { continue }
            history.dismissed.removeValue(forKey: id)
            if midRun {
                history.archivedWhileWorking?.remove(id)
                if history.archivedWhileWorking?.isEmpty == true { history.archivedWhileWorking = nil }
            }
            forgetArchive(of: id)
        }
        for id in history.dismissed.keys where history.savedSessions?[id] == nil {
            if let session = combined[id] {
                saveSession(SavedSession(snapshot: Self.snapshot(of: session), deferredAt: nil), id: id)
            }
        }
        trimArchive(now: now)
        pruneRecoveredSnapshots(in: combined, now: now)
        latest = combined
        if isLoading { isLoading = false }
        rebuild(now: now)
        if oldHistory != history { persist() }
        if !attention.isEmpty {
            onAttention?(attention.sorted(by: Self.attentionFirst))
        }
    }

    func applySummaries(from sessions: [Session]) {
        var changed = false
        for update in sessions {
            guard var current = latest[update.id], current.hasSameActivity(as: update),
                  current.stateSummary != update.stateSummary else { continue }
            current.stateSummary = update.stateSummary
            latest[update.id] = current
            changed = true
        }
        if changed { rebuild() }
    }

    /// Only an Antigravity turn traced to an agent finishes quietly by default.
    func notifiesOnCompletion(_ session: Session) -> Bool {
        completionOverrides[session.id] ?? (session.source != .antigravity || session.isAgentLaunched != true)
    }

    func setNotifyOnCompletion(_ enabled: Bool, for session: Session) {
        guard enabled != notifiesOnCompletion(session) else { return }
        completionOverrides[session.id] = enabled
        defaults?.set(completionOverrides, forKey: Self.completionOverridesKey)
        onRowsChanged?() // Drop any now-muted completion from the visible nudge.
    }

    func isAttentionPending(for session: Session) -> Bool {
        // Keep unread counts and explicit input requests independent of completion nudges.
        if session.status == .ready && !notifiesOnCompletion(session) { return false }
        return isVisible(session) && !isDeferred(session.id) && shouldReview(session, includingManual: false)
    }

    func acknowledge(_ session: Session) {
        let live = latest[session.id] ?? session
        recordRead(live)
        history.lastOpened = live.id
        rebuild()
        persist()
    }

    func markRead(_ session: Session) {
        recordRead(latest[session.id] ?? session)
        rebuild()
        persist()
    }

    func markUnread(_ session: Session) {
        var unread = history.manuallyUnread ?? []
        guard unread.insert(session.id).inserted else { return }
        history.manuallyUnread = unread
        rebuild()
        persist()
    }

    private func recordRead(_ session: Session) {
        if var unread = history.manuallyUnread {
            unread.remove(session.id)
            history.manuallyUnread = unread.isEmpty ? nil : unread
        }
        if session.status.requestsAttention {
            history.seen[session.id] = Receipt(status: session.status, activityID: session.activityID,
                                               seenAt: max(Date(), session.updatedAt))
        }
    }

    func nextAttention() -> Session? {
        activeRows.filter(\.needsReview).map(\.session).sorted(by: Self.attentionFirst).first
    }

    func session(in position: Int) -> Session? {
        session(in: position, among: shownRows)
    }

    func session(id: String) -> Session? {
        let saved = rows.first { $0.id == id }?.session
            ?? archiveRows.first { $0.id == id }?.session
            ?? favoriteRows.first { $0.id == id }?.session
        if latest[id] != nil { return saved }
        // A saved Claude terminal may be closed. Its history route can resume it in a new tab.
        for result in historyResults.values {
            if let match = result.rows?.first(where: { $0.id == id }), isIncluded(match.session) {
                return match.session
            }
        }
        return saved
    }

    private func session(in position: Int, among visible: [SessionRow]) -> Session? {
        guard position > 0, position <= visible.count else { return nil }
        return visible[position - 1].session
    }

    var enteredSession: Session? {
        guard let numberEntry, let position = Int(numberEntry) else { return nil }
        return session(in: position)
    }

    func appendJumpDigit(_ digit: String) {
        guard let numberEntry, digit.utf8.count == 1, let byte = digit.utf8.first,
              (48...57).contains(byte) else { return }
        let visible = shownRows
        let entry = numberEntry + digit
        guard !visible.isEmpty, entry.count <= String(visible.count).count,
              let position = Int(entry), position > 0 else { return }
        self.numberEntry = entry
        selectedID = session(in: position, among: visible)?.id
    }

    func setGrokMainOnly(_ enabled: Bool) {
        guard enabled != grokMainOnly else { return }
        grokMainOnly = enabled
        defaults?.set(enabled, forKey: "grokMainAgentsOnly")
        refreshSearches()
        rebuild()
    }

    /// The agents in Grok Bot's own roster, including ones with no recent chat. An agent Side Eye has not
    /// seen before joins the main agents by itself while only main agents are shown, so a bot you
    /// just created does not start out hidden.
    func setGrokRoster(_ agents: [GrokAgent]) {
        let ids = Set(agents.map(\.id))
        var changed = agents != grokRoster
        if let known = knownGrokIDs {
            let fresh = ids.subtracting(known)
            if !fresh.isEmpty {
                knownGrokIDs = known.union(fresh)
                defaults?.set(knownGrokIDs?.sorted(), forKey: "grokKnownAgentIDs")
                if grokMainOnly && includesNewGrokAgents {
                    mainGrokIDs.formUnion(fresh)
                    defaults?.set(mainGrokIDs.sorted(), forKey: "grokMainAgentIDs")
                    changed = true
                }
            }
        } else if !ids.isEmpty {
            // The first roster only sets the baseline: nothing in it is new.
            knownGrokIDs = ids
            defaults?.set(ids.sorted(), forKey: "grokKnownAgentIDs")
        }
        guard changed else { return }
        grokRoster = agents
        rebuild()
    }

    func setIncludesNewGrokAgents(_ enabled: Bool) {
        guard enabled != includesNewGrokAgents else { return }
        includesNewGrokAgents = enabled
        defaults?.set(enabled, forKey: "grokIncludeNewAgents")
    }

    /// Why the Inbox is empty for someone new: no supported app has data here, or none has a chat yet.
    enum Emptiness { case noApps, noChats, caughtUp }
    var emptiness: Emptiness {
        let apps = Source.allCases.filter { $0.isEnabled(in: defaults) }
        if !apps.contains(where: \.hasLocalData) { return .noApps }
        return latest.isEmpty && hiddenCount == 0 ? .noChats : .caughtUp
    }

    /// How many chats the last scan found for an app, shown in Side Eye or not.
    func foundCount(for source: Source, mainOnly: Bool = false) -> Int {
        latest.values.lazy.filter { session in
            session.source == source && !session.id.hasPrefix("link:")
                && (!mainOnly || self.mainGrokIDs.contains(session.id))
        }.count
    }

    func toggleGrokMain(id: String) {
        setGrokMain(id: id, isMain: !mainGrokIDs.contains(id))
    }

    func setGrokMain(id: String, isMain: Bool) {
        var selection = mainGrokIDs
        if isMain {
            guard availableGrokAgents.contains(where: { $0.id == id }), selection.insert(id).inserted else { return }
        } else {
            guard selection.remove(id) != nil else { return }
        }
        mainGrokIDs = selection
        defaults?.set(mainGrokIDs.sorted(), forKey: "grokMainAgentIDs")
        if grokMainOnly { refreshSearches() }
        rebuild()
    }

    func removeTarget(allowSelection: Bool) -> Session? {
        if allowSelection {
            // Archive and Later only act on current, unarchived chats.
            guard filter != .archive, let selectedID, !isArchived(selectedID) else { return nil }
            guard rows.contains(where: { $0.id == selectedID }) else { return nil }
            return shownRows.first { $0.id == selectedID }?.session
        }
        return rows.first { $0.id == history.lastOpened }?.session
    }

    func hide(_ session: Session) { hide([session]) }

    /// Archives chats in one step, as one change to undo.
    func hide(_ sessions: [Session]) {
        let current = sessions.compactMap { session in rows.first { $0.id == session.id }?.session }
        guard !current.isEmpty else { return }
        let archived = Set(current.map(\.id))
        let index = shownRows.firstIndex { archived.contains($0.id) }
        var midRun = history.archivedWhileWorking ?? []
        let now = Date()
        for session in current {
            let previous = history.savedSessions?[session.id]
            saveSession(SavedSession(snapshot: Self.snapshot(of: session), deferredAt: previous?.deferredAt,
                                     until: previous?.until, midRun: previous?.midRun), id: session.id)
            history.dismissed[session.id] = now
            if session.status == .working { midRun.insert(session.id) } else { midRun.remove(session.id) }
        }
        history.archivedWhileWorking = midRun.isEmpty ? nil : midRun
        trimArchive(now: now)
        pruneRecoveredSnapshots(in: latest, now: now)
        lastChange = .archive(current.map(\.id))
        rebuild()
        selectRow(afterRemoving: index)
        persist()
    }

    /// A finished reply you have already read. It stays under Review until you archive it.
    static func isReadReply(_ row: SessionRow) -> Bool {
        row.session.status == .ready && !row.needsReview
    }

    /// How many read replies the Inbox holds: what "archive all read" would clear.
    var readReplyCount: Int { activeRows.lazy.filter(Self.isReadReply).count }

    /// Archives every read reply in the Inbox in one step, as one change to undo. Returns how many.
    @discardableResult
    func archiveRead() -> Int {
        let read = activeRows.filter(Self.isReadReply).map(\.session)
        guard !read.isEmpty else { return 0 }
        // Rebuilding moves a vanished selection to the top; put it back near where it was instead.
        let index = read.contains { $0.id == selectedID } ? shownRows.firstIndex { $0.id == selectedID } : nil
        let now = Date()
        for session in read {
            saveSession(SavedSession(snapshot: Self.snapshot(of: session), deferredAt: nil), id: session.id)
            history.dismissed[session.id] = now
            history.archivedWhileWorking?.remove(session.id)
        }
        if history.archivedWhileWorking?.isEmpty == true { history.archivedWhileWorking = nil }
        trimArchive(now: now)
        pruneRecoveredSnapshots(in: latest, now: now)
        lastChange = .archive(read.map(\.id))
        rebuild()
        selectRow(afterRemoving: index)
        persist()
        return read.count
    }

    @discardableResult
    func restoreArchived(_ session: Session) -> Bool {
        guard history.dismissed.removeValue(forKey: session.id) != nil else { return false }
        let index = shownRows.firstIndex { $0.id == session.id }
        trimArchive(now: Date())
        forgetArchive(of: session.id)
        pruneRecoveredSnapshots(in: latest)
        rebuild()
        selectRow(afterRemoving: index)
        persist()
        return true
    }

    @discardableResult
    func toggleLater(_ session: Session) -> Bool? { toggleLater([session]) }

    /// Moves chats to Later, or back to the Inbox if the first of them is already in Later, as one
    /// change to undo. Returns which way they went.
    @discardableResult
    func toggleLater(_ sessions: [Session]) -> Bool? {
        let current = sessions.compactMap { session in rows.first { $0.id == session.id }?.session }
        guard let first = current.first else { return nil }
        let moved = Set(current.map(\.id))
        let index = shownRows.firstIndex { moved.contains($0.id) }
        let deferSession = history.savedSessions?[first.id]?.deferredAt == nil
        var changes: [LaterChange] = []
        for session in current {
            let previous = history.savedSessions?[session.id]
            guard (previous?.deferredAt == nil) == deferSession else { continue }
            if deferSession {
                saveSession(SavedSession(snapshot: Self.snapshot(of: session), deferredAt: Date(),
                                         midRun: session.status == .working ? true : nil), id: session.id)
            } else if latest[session.id] == nil, let previous {
                saveSession(SavedSession(snapshot: previous.snapshot, deferredAt: nil), id: session.id)
            } else {
                saveSession(nil, id: session.id)
            }
            changes.append(LaterChange(id: session.id, previous: previous))
        }
        lastChange = .later(changes)
        rebuild()
        selectRow(afterRemoving: index)
        persist()
        return deferSession
    }

    /// Moves a chat to Later until a time, when it comes back to the Inbox marked unread.
    /// A chat already in Later just gets the new time.
    @discardableResult
    func deferSession(_ session: Session, until: Date?) -> Bool {
        guard let current = rows.first(where: { $0.id == session.id })?.session else { return false }
        let index = shownRows.firstIndex { $0.id == current.id }
        let previous = history.savedSessions?[current.id]
        let alreadyLater = previous?.deferredAt != nil
        saveSession(SavedSession(snapshot: Self.snapshot(of: current), deferredAt: previous?.deferredAt ?? Date(),
                                 until: until,
                                 midRun: alreadyLater ? previous?.midRun : (current.status == .working ? true : nil)),
                    id: current.id)
        lastChange = .later([LaterChange(id: current.id, previous: previous)])
        rebuild()
        selectRow(afterRemoving: index)
        persist()
        return true
    }

    /// When a chat in Later is due back, or nil if it waits for you.
    func returnDate(for id: String) -> Date? {
        history.savedSessions?[id]?.until
    }

    /// Brings back chats whose Later time has passed, marked unread so they get noticed.
    private func returnDueChats(now: Date) {
        guard let saved = history.savedSessions else { return }
        let due = saved.filter { _, entry in entry.deferredAt != nil && (entry.until.map { $0 <= now } ?? false) }
        guard !due.isEmpty else { return }
        var unread = history.manuallyUnread ?? []
        for (id, entry) in due {
            saveSession(latest[id] == nil ? SavedSession(snapshot: entry.snapshot, deferredAt: nil) : nil, id: id)
            unread.insert(id)
        }
        history.manuallyUnread = unread
        if case .later(let changes) = lastChange, changes.contains(where: { due[$0.id] != nil }) { lastChange = nil }
        persist()
    }

    private func selectRow(afterRemoving index: Int?) {
        let visible = shownRows
        if let index, !visible.isEmpty, (numberEntry ?? "").isEmpty {
            selectedID = visible[min(index, visible.count - 1)].id
        }
    }

    private func saveSession(_ saved: SavedSession?, id: String) {
        var sessions = history.savedSessions ?? [:]
        sessions[id] = saved
        history.savedSessions = sessions.isEmpty ? nil : sessions
    }

    private static func snapshot(of session: Session) -> Session {
        // A saved route can outlive its source scan, but its reported state cannot.
        Session(id: session.id, source: session.source, title: session.title, detail: session.detail,
                status: .unknown, updatedAt: session.updatedAt, route: session.route,
                completedAt: session.completedAt, isAutomationRun: session.isAutomationRun,
                isSubchat: session.isSubchat, isAgentLaunched: session.isAgentLaunched)
    }

    private func trimArchive(now: Date) {
        let expiry = now.addingTimeInterval(-Self.historyRetention)
        var kept = history.dismissed.filter { $0.value >= expiry }
        if kept.count > Self.maxArchived {
            let newest = kept.sorted { lhs, rhs in
                lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
            }.prefix(Self.maxArchived)
            kept = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        // A chat that leaves the Archive is forgotten, saved copy and all. Left behind, the copy would
        // count as a chat its app stopped reporting, and the chat would come back as an idle one.
        for id in history.dismissed.keys where kept[id] == nil { saveSession(nil, id: id) }
        history.dismissed = kept
        if let midRun = history.archivedWhileWorking {
            let active = midRun.filter { kept[$0] != nil }
            history.archivedWhileWorking = active.isEmpty ? nil : active
        }
    }

    private func pruneRecoveredSnapshots(in current: [String: Session], now: Date = Date()) {
        guard let saved = history.savedSessions else { return }
        let expiry = now.addingTimeInterval(-Self.historyRetention)
        var remaining = saved.filter { id, entry in
            entry.deferredAt != nil || history.dismissed[id] != nil
                || (current[id] == nil && entry.snapshot.updatedAt >= expiry)
        }
        let loose = remaining.filter { id, entry in
            entry.deferredAt == nil && history.dismissed[id] == nil
        }
        if loose.count > Self.maxArchived {
            let drop = loose.sorted { lhs, rhs in
                let a = lhs.value.snapshot.updatedAt, b = rhs.value.snapshot.updatedAt
                return a != b ? a > b : lhs.key < rhs.key
            }.dropFirst(Self.maxArchived)
            for item in drop { remaining.removeValue(forKey: item.key) }
        }
        history.savedSessions = remaining.isEmpty ? nil : remaining
    }

    func isDeferred(_ id: String) -> Bool {
        history.savedSessions?[id]?.deferredAt != nil
    }

    func undoHide() -> Bool {
        guard let lastChange else { return false }
        self.lastChange = nil
        switch lastChange {
        case .archive(let ids):
            let restored = ids.filter { history.dismissed.removeValue(forKey: $0) != nil }
            guard !restored.isEmpty else { return false }
            trimArchive(now: Date())
            pruneRecoveredSnapshots(in: latest)
        case .later(let changes):
            for change in changes {
                if change.previous == nil, latest[change.id] == nil, let saved = history.savedSessions?[change.id] {
                    saveSession(SavedSession(snapshot: saved.snapshot, deferredAt: nil), id: change.id)
                } else {
                    saveSession(change.previous, id: change.id)
                }
            }
        }
        rebuild()
        persist()
        return true
    }

    /// Drops a chat from the change Undo would reverse, once it has left Archive some other way.
    private func forgetArchive(of id: String) {
        guard case .archive(let ids) = lastChange, ids.contains(id) else { return }
        let rest = ids.filter { $0 != id }
        lastChange = rest.isEmpty ? nil : .archive(rest)
    }

    func restoreHidden() {
        history.dismissed.removeAll()
        history.archivedWhileWorking = nil
        if case .archive = lastChange { lastChange = nil }
        pruneRecoveredSnapshots(in: latest)
        rebuild()
        persist()
    }

    func addLink(title: String, source: Source, url: URL) {
        if let existing = history.links.first(where: { $0.route == .url(url.absoluteString) }) {
            history.dismissed.removeValue(forKey: existing.id)
            history.links.removeAll { $0.id == existing.id }
            latest.removeValue(forKey: existing.id)
            saveSession(nil, id: existing.id)
        }
        let session = Session(id: "link:" + UUID().uuidString, source: source, title: title,
                              detail: Session.linkDetail, status: .unknown, updatedAt: Date(),
                              route: .url(url.absoluteString))
        history.links.append(session)
        latest[session.id] = session
        rebuild()
        persist()
    }

    func refreshPreferences() {
        refreshSearches()
        rebuild()
    }

    private func rebuild(now: Date = Date()) {
        // Settings offers every agent in Grok Bot's roster plus any Grok chat Side Eye has seen, archived
        // or not, so an agent can be marked as main before it is next active.
        var grokByID = Dictionary(grokRoster.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for session in latest.values where session.source == .grok {
            grokByID[session.id] = GrokAgent(id: session.id, title: session.title, createdAt: grokByID[session.id]?.createdAt)
        }
        let grokAgents = grokByID.values.sorted {
            let titleOrder = $0.title.localizedStandardCompare($1.title)
            return titleOrder == .orderedSame ? $0.id < $1.id : titleOrder == .orderedAscending
        }
        if availableGrokAgents != grokAgents { availableGrokAgents = grokAgents }

        returnDueChats(now: now)
        let staleBefore = now.addingTimeInterval(-Self.staleAge)
        let snapshots = history.savedSessions?.values.compactMap { saved in
            latest[saved.snapshot.id] == nil ? saved.snapshot : nil
        } ?? []
        let sessions = Array(latest.values) + snapshots
        let result = sessions.filter { isVisible($0) }.sorted(by: Self.completionFirst)
            .map { makeRow($0, staleBefore: staleBefore) }
        let deferred = result.compactMap { row -> (SessionRow, Date)? in
            guard let date = history.savedSessions?[row.id]?.deferredAt else { return nil }
            return (row, date)
        }.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.id < rhs.0.id
        }.map(\.0)
        let archived = history.dismissed.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.compactMap { id, _ in
            (latest[id] ?? history.savedSessions?[id]?.snapshot).map { makeRow($0, staleBefore: staleBefore) }
        }
        let rowsByID = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0) })
        let favorites = pinnedIDs.compactMap { id -> SessionRow? in
            if let row = rowsByID[id] { return row }
            guard let session = latest[id] ?? history.favorites?[id],
                  session.source.isEnabled(in: defaults) else { return nil }
            return makeRow(session, staleBefore: staleBefore)
        }
        if hiddenCount != history.dismissed.count { hiddenCount = history.dismissed.count }
        let working = result.filter { $0.session.status == .working }
        workingSince = Dictionary(uniqueKeysWithValues: working.map { row in
            (row.id, workingSince[row.id] ?? row.session.updatedAt)
        })
        mergedHistory.removeAll()
        if rows != result || laterRows != deferred || archiveRows != archived || favoriteRows != favorites {
            if rows != result { rows = result }
            if laterRows != deferred { laterRows = deferred }
            if archiveRows != archived { archiveRows = archived }
            if favoriteRows != favorites { favoriteRows = favorites }
            syncSelection()
            onRowsChanged?()
        }
    }

    private func makeRow(_ session: Session, staleBefore: Date) -> SessionRow {
        let needsReview = shouldReview(session)
        let lastActivity = max(session.updatedAt, session.completedAt ?? .distantPast)
        return SessionRow(session: session, needsReview: needsReview,
                          isManuallyUnread: history.manuallyUnread?.contains(session.id) == true,
                          isStale: session.status == .idle && !needsReview &&
                            lastActivity > .distantPast && lastActivity <= staleBefore)
    }

    private func syncSelection(resetNumber: Bool = false) {
        let visible = shownRows
        let nextSelection: String?
        if visible.isEmpty {
            if numberEntry != nil { numberEntry = nil }
            nextSelection = nil
        } else {
            if let entry = numberEntry, !entry.isEmpty,
               resetNumber || entry.count > String(visible.count).count {
                numberEntry = ""
            }
            if let entry = numberEntry, !entry.isEmpty {
                nextSelection = Int(entry).flatMap { session(in: $0, among: visible)?.id }
            } else {
                nextSelection = visible.contains { $0.id == selectedID } ? selectedID : visible.first?.id
            }
        }
        if selectedID != nextSelection { selectedID = nextSelection }
        pruneMarks()
    }

    private func shouldReview(_ session: Session, includingManual: Bool = true) -> Bool {
        if includingManual && history.manuallyUnread?.contains(session.id) == true { return true }
        guard session.status.requestsAttention else { return false }
        // A reply its own app shows as read is read here too, whether it sits under Review or, because it
        // ends with a question, under Needs you. Requests made in the middle of a run carry no such mark.
        if session.reviewedBySource == true { return false }
        guard let receipt = history.seen[session.id], receipt.status == session.status else { return true }
        if let activityID = session.activityID { return receipt.activityID != activityID }
        return session.updatedAt > receipt.seenAt
    }

    /// Later is a pause, not a mute: a chat there comes back to the Inbox when its agent finishes a turn,
    /// starts one or asks for you, the way an archived chat does. One moved to Later mid-run comes back
    /// when that run ends. A chat that is also archived stays put unless the archive lets it go too.
    private func returnActiveChatsFromLater(in current: [String: Session]) {
        guard let saved = history.savedSessions else { return }
        for (id, entry) in saved {
            guard let movedAt = entry.deferredAt, let session = current[id],
                  Self.hasActivity(session, after: movedAt, midRun: entry.midRun == true) else { continue }
            if let archivedAt = history.dismissed[id],
               !Self.hasActivity(session, after: archivedAt, midRun: history.archivedWhileWorking?.contains(id) == true) {
                continue
            }
            saveSession(nil, id: id)
            if case .later(let changes) = lastChange, changes.contains(where: { $0.id == id }) { lastChange = nil }
        }
    }

    private func isVisible(_ session: Session) -> Bool {
        history.dismissed[session.id] == nil && isIncluded(session)
    }

    private func isIncluded(_ session: Session) -> Bool {
        guard session.source.isEnabled(in: defaults),
              showsAutomationRuns || session.isAutomationRun != true,
              showsSubchats || session.isSubchat != true else { return false }
        return session.source != .grok || !grokMainOnly || mainGrokIDs.contains(session.id)
    }

    /// A new turn finished, started or asked for you after the given date. Timestamps alone don't count,
    /// so an idle chat whose file was touched stays archived. For a chat archived mid-run, only the end of
    /// that run counts.
    static func hasActivity(_ session: Session, after date: Date, midRun: Bool = false) -> Bool {
        switch session.status {
        case .ready: (session.completedAt ?? .distantPast) > date
        case .needsInput: session.updatedAt > date
        case .working: !midRun && session.updatedAt > date
        case .idle, .unknown: false
        }
    }

    private static func needsAction(_ row: SessionRow) -> Bool {
        row.session.status == .needsInput || row.needsReview
    }

    private static func actionPriority(_ row: SessionRow) -> Int {
        switch (row.session.status, row.needsReview) {
        case (.needsInput, true): 0
        case (.ready, true): 1
        case (.needsInput, false): 2
        default: 3
        }
    }

    private static func actionFirst(_ a: SessionRow, _ b: SessionRow) -> Bool {
        let first = actionPriority(a)
        let second = actionPriority(b)
        if first != second { return first < second }
        return attentionFirst(a.session, b.session)
    }

    /// Newest first, by a moment that reading never changes: when a request arrived, a reply
    /// finished, a turn started or a chat went quiet.
    private func order(within group: SessionGroup) -> (SessionRow, SessionRow) -> Bool {
        let since = workingSince
        return { a, b in
            let first = group == .working ? since[a.id] ?? a.session.updatedAt : Self.shownDate(a)
            let second = group == .working ? since[b.id] ?? b.session.updatedAt : Self.shownDate(b)
            return first != second ? first > second : a.id < b.id
        }
    }

    /// The same moment the row's timestamp shows; rows without one sort last.
    private static func shownDate(_ row: SessionRow) -> Date {
        let session = row.session
        switch session.status {
        case .ready: return session.completedAt ?? session.updatedAt
        case .idle: return max(session.updatedAt, session.completedAt ?? .distantPast)
        case .unknown: return .distantPast
        case .working, .needsInput: return session.updatedAt
        }
    }

    private static func completionFirst(_ a: Session, _ b: Session) -> Bool {
        let first = a.completedAt ?? .distantPast
        let second = b.completedAt ?? .distantPast
        if first != second { return first > second }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.id < b.id
    }

    private static func attentionFirst(_ a: Session, _ b: Session) -> Bool {
        func rank(_ status: SessionStatus) -> Int {
            switch status {
            case .needsInput: 0
            case .ready: 1
            case .working: 2
            case .idle: 3
            case .unknown: 4
            }
        }
        if rank(a.status) != rank(b.status) { return rank(a.status) < rank(b.status) }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.id < b.id
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(history) {
            defaults?.set(data, forKey: "sessionHistory")
        }
    }
}
