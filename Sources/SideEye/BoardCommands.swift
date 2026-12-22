import AppKit

/// Everything the board does, in one list. The keys, the ⌘K palette and the ? sheet all read it, so a
/// shortcut is shown exactly where it works.
enum BoardAction: String, CaseIterable, Identifiable {
    // Navigate
    case moveDown, moveUp, moveLeft, moveRight, columnTop, columnBottom, nextAttention
    case goWorking, goNeedsYou, goReview, goIdle, filter
    case previousProject, nextProject, allProjects, goProject
    // Select
    case mark, markDown, markUp, markAll, clearMarks
    // Chats
    case open, archive, later, favorite, toggleRead, rebrief, copyBrief, undo
    // View
    case peek, detailDown, detailUp, palette, help, escape
    case toggleWorking, toggleNeedsYou, toggleReview, toggleIdle
    case switchMode, deeper, shallower, onlyWaiting
    // Window
    case fullScreen, settings, closeBoard

    var id: String { rawValue }

    enum Group: String, CaseIterable {
        case navigate = "Navigate", select = "Select", chats = "Chats", view = "View", window = "Window"
    }

    var group: Group {
        switch self {
        case .moveDown, .moveUp, .moveLeft, .moveRight, .columnTop, .columnBottom, .nextAttention,
             .goWorking, .goNeedsYou, .goReview, .goIdle, .filter,
             .previousProject, .nextProject, .allProjects, .goProject: .navigate
        case .mark, .markDown, .markUp, .markAll, .clearMarks: .select
        case .open, .archive, .later, .favorite, .toggleRead, .rebrief, .copyBrief, .undo: .chats
        case .peek, .detailDown, .detailUp, .palette, .help, .escape,
             .toggleWorking, .toggleNeedsYou, .toggleReview, .toggleIdle,
             .switchMode, .deeper, .shallower, .onlyWaiting: .view
        case .fullScreen, .settings, .closeBoard: .window
        }
    }

    /// The name in the ? sheet, and in the palette when nothing about the chats changes it.
    var title: String {
        switch self {
        case .moveDown: "Move down"
        case .moveUp: "Move up"
        case .moveLeft: "Previous column"
        case .moveRight: "Next column"
        case .columnTop: "Top of the column"
        case .columnBottom: "Bottom of the column"
        case .nextAttention: "Next chat that needs you"
        case .goWorking: "Go to Working"
        case .goNeedsYou: "Go to Needs you"
        case .goReview: "Go to Review"
        case .goIdle: "Go to Idle"
        case .filter: "Filter chats"
        case .previousProject: "Previous project"
        case .nextProject: "Next project"
        case .allProjects: "Show all projects"
        case .goProject: "Go to a project"
        case .mark: "Select or unselect"
        case .markDown: "Select down"
        case .markUp: "Select up"
        case .markAll: "Select all"
        case .clearMarks: "Clear the selection"
        case .open: "Open in its app"
        case .archive: "Archive"
        case .later: "Move to Later"
        case .favorite: "Favorite or unfavorite"
        case .toggleRead: "Mark read or unread"
        case .rebrief: "Brief again with Codex"
        case .copyBrief: "Copy the brief"
        case .undo: "Undo"
        case .peek: "Show or hide the detail"
        case .detailDown: "Scroll the detail down"
        case .detailUp: "Scroll the detail up"
        case .palette: "Command palette"
        case .help: "Keyboard shortcuts"
        case .escape: "Back: close, clear, unselect"
        case .toggleWorking: "Show or hide Working"
        case .toggleNeedsYou: "Show or hide Needs you"
        case .toggleReview: "Show or hide Review"
        case .toggleIdle: "Show or hide Idle"
        case .switchMode: "Switch between List and Columns"
        case .deeper: "More of every chat"
        case .shallower: "Less of every chat"
        case .onlyWaiting: "Only chats that need you"
        case .fullScreen: "Full screen"
        case .settings: "Settings"
        case .closeBoard: "Close the board"
        }
    }

    /// Whether it does anything in this view of the board.
    func isAvailable(in mode: BoardMode) -> Bool {
        switch self {
        case .moveLeft, .moveRight, .allProjects, .toggleWorking, .toggleNeedsYou, .toggleReview, .toggleIdle,
             .detailDown, .detailUp: mode == .columns
        case .goProject, .deeper, .shallower, .onlyWaiting: mode == .zoom
        default: true
        }
    }

    /// The name in a view of the board: one has a list, the other columns.
    func title(in mode: BoardMode) -> String {
        guard mode == .zoom else { return title }
        switch self {
        case .columnTop: return "Top of the list"
        case .columnBottom: return "Bottom of the list"
        case .peek: return "Open or close this chat"
        default: return title
        }
    }

    /// Its keys in a view of the board. The same keys do the matching thing in both: numbers go to a group,
    /// and ← → step sideways, through columns or depths.
    func keys(in mode: BoardMode) -> [[String]] {
        guard mode == .zoom, column != nil else { return keys }
        return keys.filter { $0.count > 1 }
    }

    /// Each way to press it; a way with two keys is a sequence, such as G then W.
    var keys: [[String]] {
        switch self {
        case .moveDown: [["↓"], ["J"]]
        case .moveUp: [["↑"], ["K"]]
        case .moveLeft: [["←"]]
        case .moveRight: [["→"]]
        case .columnTop: [["⌥↑"]]
        case .columnBottom: [["⌥↓"]]
        case .nextAttention: [["N"]]
        case .goWorking: [["1"], ["G", "W"]]
        case .goNeedsYou: [["2"], ["G", "N"]]
        case .goReview: [["3"], ["G", "R"]]
        case .goIdle: [["4"], ["G", "I"]]
        case .previousProject: [["["]]
        case .nextProject: [["]"]]
        case .allProjects: [["0"]]
        case .goProject: [["1–9"]]
        case .filter: [["/"], ["⌘F"]]
        case .mark: [["X"]]
        case .markDown: [["⇧↓"], ["⇧J"]]
        case .markUp: [["⇧↑"], ["⇧K"]]
        case .markAll: [["⌘A"]]
        case .clearMarks: [["esc"]]
        case .open: [["↵"], ["O"]]
        case .archive: [["E"], ["⌫"]]
        case .later: [["L"]]
        case .favorite: [["F"]]
        case .toggleRead: [["U"]]
        case .rebrief: [["R"]]
        case .copyBrief: [["⌘⇧C"]]
        case .undo: [["Z"], ["⌘Z"]]
        case .peek: [["Space"]]
        case .detailDown: [["PgDn"]]
        case .detailUp: [["PgUp"]]
        case .palette: [["⌘K"]]
        case .help: [["?"]]
        case .escape: [["esc"]]
        case .toggleWorking: [["⇧1"]]
        case .toggleNeedsYou: [["⇧2"]]
        case .toggleReview: [["⇧3"]]
        case .toggleIdle: [["⇧4"]]
        case .switchMode: [["V"]]
        case .deeper: [["→"]]
        case .shallower: [["←"]]
        case .onlyWaiting: [["⇧N"]]
        case .fullScreen: [["⌃⌘F"]]
        case .settings: [["⌘,"]]
        case .closeBoard: [["⌘W"]]
        }
    }

    /// Acts on the selected chats, or the one in focus: the palette leaves it out when there is none.
    var needsChat: Bool { group == .chats && self != .undo }

    /// In the ? sheet but not the palette: moving the focus means nothing from a list of commands.
    var inPalette: Bool {
        switch self {
        case .moveDown, .moveUp, .moveLeft, .moveRight, .markDown, .markUp, .escape, .detailDown, .detailUp,
             .goProject, .palette: false
        default: true
        }
    }

    var column: BoardColumn? {
        switch self {
        case .goWorking, .toggleWorking: .working
        case .goNeedsYou, .toggleNeedsYou: .needsYou
        case .goReview, .toggleReview: .review
        case .goIdle, .toggleIdle: .idle
        default: nil
        }
    }

    // MARK: Keys

    /// A key press, as the board reads it. `text` keeps Shift, so ⇧/ is "?".
    struct Press: Equatable {
        var code: UInt16
        var text: String
        var command = false
        var shift = false
        var option = false
        var control = false

        init(code: UInt16, text: String, command: Bool = false, shift: Bool = false, option: Bool = false,
             control: Bool = false) {
            self.code = code
            self.text = text
            self.command = command
            self.shift = shift
            self.option = option
            self.control = control
        }

        init(_ event: NSEvent) {
            let flags = event.modifierFlags
            self.init(code: event.keyCode, text: event.charactersIgnoringModifiers ?? "",
                      command: flags.contains(.command), shift: flags.contains(.shift),
                      option: flags.contains(.option), control: flags.contains(.control))
        }

        var letter: String { text.lowercased() }
    }

    /// Starts G sequences.
    static let chordKey = "g"

    /// What a key does, given the first key of a sequence when one was pressed. Nil leaves it to the menus,
    /// such as ⌘W and ⌃⌘F.
    static func action(for press: Press, chord: String?, mode: BoardMode = .columns) -> BoardAction? {
        if mode == .zoom, chord == nil, !press.command, !press.control, !press.option {
            if let action = zoomAction(for: press) { return action }
            // What only the columns have must not change them unseen.
            return self.action(for: press, chord: nil).flatMap { $0.isAvailable(in: .zoom) ? $0 : nil }
        }
        if chord == chordKey {
            guard !press.command, !press.control, !press.option else { return nil }
            switch press.letter {
            case "w": return .goWorking
            case "n": return .goNeedsYou
            case "r": return .goReview
            case "i": return .goIdle
            default: return nil
            }
        }
        if press.control { return nil }
        if press.command {
            switch (press.letter, press.shift) {
            case ("k", false): return .palette
            case ("a", false): return .markAll
            case ("z", false): return .undo
            case ("f", false): return .filter
            case ("c", true): return .copyBrief
            default: return nil
            }
        }
        if press.option {
            switch press.code {
            case 126: return .columnTop
            case 125: return .columnBottom
            default: return nil
            }
        }
        switch press.code {
        case 53: return .escape
        case 125: return press.shift ? .markDown : .moveDown
        case 126: return press.shift ? .markUp : .moveUp
        case 123: return press.shift ? nil : .moveLeft
        case 124: return press.shift ? nil : .moveRight
        case 36, 76: return .open
        case 51, 117: return .archive
        case 49: return .peek
        case 121: return .detailDown
        case 116: return .detailUp
        default: break
        }
        if press.text == "?" { return .help }
        if press.shift {
            // ⇧1–⇧4 by key, whatever symbol the layout puts there.
            switch press.code {
            case 18: return .toggleWorking
            case 19: return .toggleNeedsYou
            case 20: return .toggleReview
            case 21: return .toggleIdle
            default: break
            }
            switch press.letter {
            case "j": return .markDown
            case "k": return .markUp
            default: return nil
            }
        }
        switch press.letter {
        case "j": return .moveDown
        case "k": return .moveUp
        case "n": return .nextAttention
        case "1": return .goWorking
        case "2": return .goNeedsYou
        case "3": return .goReview
        case "4": return .goIdle
        case "[": return .previousProject
        case "]": return .nextProject
        case "0": return .allProjects
        case "/": return .filter
        case "x": return .mark
        case "o": return .open
        case "e": return .archive
        case "l": return .later
        case "f", "p": return .favorite
        case "u": return .toggleRead
        case "r": return .rebrief
        case "v": return .switchMode
        case "z": return .undo
        default: return nil
        }
    }

    /// The keys that mean something else in Zoom.
    private static func zoomAction(for press: Press) -> BoardAction? {
        switch press.code {
        case 123 where !press.shift: return .shallower
        case 124 where !press.shift: return .deeper
        default: break
        }
        if press.shift { return press.letter == "n" ? .onlyWaiting : nil }
        return ("1"..."9").contains(press.letter) && press.letter.count == 1 ? .goProject : nil
    }

    // MARK: Palette

    /// How well the palette's query fits a name: words found in it first, then letters in order, as in
    /// "arch" for Archive or "gtw" for Go to Working. Nil when it does not fit.
    static func score(_ query: String, _ name: String) -> Int? {
        let query = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return 0 }
        let name = name.lowercased()
        if name.hasPrefix(query) { return 0 }
        let words = query.split(whereSeparator: \.isWhitespace)
        if words.allSatisfy({ name.contains($0) }) {
            return name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .contains { $0.hasPrefix(words[0]) } ? 1 : 2
        }
        var rest = Substring(name)
        for character in query where !character.isWhitespace {
            guard let index = rest.firstIndex(of: character) else { return nil }
            rest = rest[rest.index(after: index)...]
        }
        return 3
    }
}

/// The ⌘K palette while it is open.
struct BoardPalette: Equatable {
    var query = ""
    var index = 0
}

/// A line in the palette: a command, project, or chat to go to.
enum BoardPaletteItem: Identifiable, Equatable {
    case action(BoardAction, title: String)
    case project(id: String, title: String)
    /// A history match has no card on the board. Return opens it in its app.
    case chat(SessionRow, column: BoardColumn?, title: String)

    var id: String {
        switch self {
        case .action(let action, _): "action:" + action.rawValue
        case .project(let id, _): "scope:" + id
        case .chat(let row, _, _): "chat:" + row.id
        }
    }
}
