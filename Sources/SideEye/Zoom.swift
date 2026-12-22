import Foundation

/// The two ways the board shows its chats.
enum BoardMode: String {
    /// One list to zoom into: a verdict for each chat, then one line, then everything.
    case zoom
    /// A column for each state.
    case columns

    var title: String { self == .zoom ? "List" : "Columns" }
}

/// How much of a chat Zoom shows.
enum ZoomDepth: Int, CaseIterable, Identifiable {
    case verdict = 1, line, all

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .verdict: "Verdict"
        case .line: "One line"
        // Not "All", which beside Needs you reads as all chats.
        case .all: "Full"
        }
    }

    func stepped(_ by: Int) -> ZoomDepth {
        ZoomDepth(rawValue: max(1, min(3, rawValue + by))) ?? self
    }
}

/// What is going on in a chat, as the icon in front of it says. In the order the list has them.
enum ZoomStatus: Int, CaseIterable, Identifiable {
    /// It waits for you: the app says so, or its notes have a point only you can settle.
    case needsYou
    /// The agent has stopped, and its notes have something to look out for.
    case toCheck
    /// A reply you haven't read, with nothing open.
    case new
    /// The agent is at it. What it has open is its business until it is done.
    case working
    /// Nothing new since you last looked.
    case seen

    var id: Int { rawValue }

    /// With a number before it, at the top of the list.
    func label(_ count: Int) -> String {
        switch self {
        case .needsYou: count == 1 ? "needs you" : "need you"
        case .toCheck: "to check"
        case .new: "new"
        case .working: "working"
        case .seen: "seen"
        }
    }

    /// In a tooltip, and for VoiceOver.
    var title: String {
        switch self {
        case .needsYou: "Needs you"
        case .toCheck: "Something to check"
        case .new: "New reply"
        case .working: "Working"
        case .seen: "Seen, nothing new"
        }
    }
}

/// One chat as Zoom shows it.
struct ZoomChat: Identifiable, Equatable {
    let row: SessionRow
    let projectID: String
    let project: String
    let title: String
    let verdict: String
    /// What the chat has been about, for the deepest level.
    let story: String?
    /// Codex's notes, only while they are about the chat's current turn.
    let notes: ChatNotes?
    /// A fixed rule, because Codex's own idea of importance changes from one brief to the next.
    let status: ZoomStatus

    var id: String { row.id }

    var isUnread: Bool { row.needsReview || row.isManuallyUnread }
    var needsYou: Bool { status == .needsYou }

    /// The chat's name, unless the verdict has said it: "Reviewing the branches" needs no "Branches review".
    var subject: String {
        func stems(_ text: String) -> Set<Substring> {
            Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map { $0.prefix(5) })
        }
        let small: Set<Substring> = ["a", "an", "the", "of", "in", "on", "for", "to", "and"]
        let name = stems(title).subtracting(small)
        // One new word in four or more tells you nothing either.
        return name.subtracting(stems(verdict)).count * 4 <= name.count ? "" : title
    }

    init(row: SessionRow, projectID: String, project: String, copy: BoardCardCopy, notes: ChatNotes?, story: String?) {
        self.row = row
        self.projectID = projectID
        self.project = project
        self.notes = notes
        title = copy.title
        // Without a verdict, the chat's own update, unless that says nothing either.
        // "Search index underway" for a chat of that very name says nothing either.
        let known = copy.title + " underway ongoing progress"
        let shown = [notes?.verdict, copy.update].compactMap { $0 }
            .first { !ChatNotes.fitsAnyChat($0) && !LocalSummaryEngine.addsNothing(to: known, $0) } ?? copy.title
        verdict = shown
        // A chat without notes has only its summary: once is enough.
        self.story = story.flatMap { $0.lowercased().hasSuffix(shown.lowercased()) ? nil : $0 }
        // An agent at work is not waiting, whatever was open when it began.
        let working = row.session.status == .working
        status = row.session.status == .needsInput || (!working && notes?.isStuck == true) ? .needsYou
            : working ? .working
            : notes?.watch.isEmpty == false ? .toCheck
            : row.needsReview || row.isManuallyUnread ? .new : .seen
    }

    var line: String? { notes.flatMap { $0.line.isEmpty ? nil : $0.line } }
    var answers: [String] { needsYou ? notes?.answers ?? [] : [] }
    var searchText: String { [title, verdict, line].compactMap { $0 }.joined(separator: " ") }
}

struct ZoomSection: Identifiable, Equatable {
    let id: String
    let title: String
    let chats: [ZoomChat]
}

/// The list Zoom draws, in order.
struct ZoomList: Equatable {
    var sections: [ZoomSection] = []
    /// Chats that showing only one status leaves out.
    var hidden = 0

    var chats: [ZoomChat] { sections.flatMap(\.chats) }

    /// `projects` come in the board's order, `matching` are the chats a filter leaves, nil for all. Inside a
    /// project what matters more comes first; chats that matter alike keep the board's order.
    @MainActor static func make(_ projects: [(section: CockpitSection, chats: [ZoomChat])], only: ZoomStatus? = nil,
                                matching: Set<String>? = nil) -> ZoomList {
        var list = ZoomList()
        for (section, chats) in projects {
            let matched = chats.filter { matching?.contains($0.id) ?? true }
            let shown = matched.filter { only == nil || $0.status == only }
            list.hidden += matched.count - shown.count
            guard !shown.isEmpty else { continue }
            let sorted = shown.enumerated().sorted {
                ($0.element.status.rawValue, $0.offset) < ($1.element.status.rawValue, $1.offset)
            }
            list.sections.append(ZoomSection(id: section.id, title: section.title, chats: sorted.map(\.element)))
        }
        return list
    }
}

/// Where the list should be after it changed.
struct ZoomScroll: Equatable {
    enum Target: Equatable {
        /// The chat you are on stays where it was on screen.
        case keep
        /// Back to the top, for a different list.
        case top
        /// Just far enough to show the chat you are on.
        case reveal
        /// This project's heading at the top.
        case project(String)
    }

    var target = Target.keep
    var step = 0
}

/// Where the rows are on screen, by chat, in the list's own coordinates. The view fills it in.
@MainActor
final class ZoomFrames {
    var rows: [String: CGRect] = [:]
    var height: CGFloat = 0
}
