import Foundation

/// What Zoom shows of a chat, from a verdict you read in a second down to the points behind it. Codex
/// writes it together with the brief; `checked` then drops what the chat itself does not back up.
struct ChatNotes: Codable, Equatable, Sendable {
    struct Done: Codable, Equatable, Sendable {
        var head: String
        var detail: String
    }

    struct Watch: Codable, Equatable, Sendable {
        var head: String
        var detail: String
        /// The work can't go on until the user, and only the user, settles this.
        var stuck: Bool
    }

    /// How far the work got.
    enum Reach: String, Codable, CaseIterable, Sendable {
        case nothing, made, pushed, live

        var label: String {
            switch self {
            case .nothing: "nothing built"
            case .made: "not shipped yet"
            case .pushed: "pushed"
            case .live: "live"
            }
        }

        /// Nil where there is nothing to show.
        var symbol: String? {
            switch self {
            case .nothing: nil
            case .made: "laptopcomputer"
            case .pushed: "arrow.up.circle"
            case .live: "globe"
            }
        }
    }

    struct Picture: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case none, compare, checks }

        struct Row: Codable, Equatable, Sendable {
            var label: String
            var value: Double? = nil
            var of: Double? = nil
            var ok: Bool? = nil
        }

        var kind: Kind
        var title: String
        var unit: String
        var rows: [Row]

        static let none = Picture(kind: .none, title: "", unit: "", rows: [])
    }

    /// Where the chat stands, in a few plain words.
    var verdict = ""
    /// The one fact to know next, and the words in it that carry it.
    var line = ""
    var key = ""
    var reach = Reach.nothing
    var done: [Done] = []
    var watch: [Watch] = []
    var picture = Picture.none
    /// What the user could tap to settle a stuck point.
    var answers: [String] = []

    var isStuck: Bool { watch.contains(where: \.stuck) }

    /// Nothing to show. A verdict alone can be missing: what waits for you still counts without it.
    var isBlank: Bool { verdict.isEmpty && line.isEmpty && done.isEmpty && watch.isEmpty }

    // MARK: Checking

    /// The notes with everything taken out that `source`, the text Codex was given, does not support: points
    /// and verdicts with a number that is not in it, answers with nothing to settle, and pictures that
    /// would mislead or say nothing.
    func checked(against source: String) -> ChatNotes {
        let known = Self.numbers(in: source, spelledOut: true)
        func holds(_ text: String...) -> Bool {
            Self.numbers(in: text.joined(separator: " ")).isSubset(of: known)
        }
        var notes = self
        // A verdict and its line are read like headings, which end without a full stop.
        func heading(_ text: String, _ limit: Int) -> String {
            let text = Self.plain(text, limit)
            return text.hasSuffix(".") && !text.hasSuffix("..") ? String(text.dropLast()) : text
        }
        notes.verdict = heading(verdict, 60)
        if Self.fitsAnyChat(notes.verdict) { notes.verdict = "" }
        notes.line = heading(line, 160)
        notes.key = Self.plain(key, 60)
        if !holds(notes.verdict) { notes.verdict = "" }
        if !holds(notes.line) { notes.line = "" }
        notes.done = done.map { Done(head: Self.plain($0.head, 60), detail: Self.plain($0.detail, 220)) }
            .filter { !$0.head.isEmpty && holds($0.head, $0.detail) }.prefix(3).map { $0 }
        notes.watch = watch.map { Watch(head: Self.plain($0.head, 60), detail: Self.plain($0.detail, 220), stuck: $0.stuck) }
            .filter { !$0.head.isEmpty && holds($0.head, $0.detail) }.prefix(3).map { $0 }
        notes.answers = notes.isStuck
            ? answers.map { Self.plain($0, 32) }.filter { !$0.isEmpty && holds($0) }.prefix(3).map { $0 } : []
        // The bold words must be in the line, and must not favour one of two options.
        if notes.answers.count > 1 || notes.line.range(of: notes.key, options: .caseInsensitive) == nil { notes.key = "" }
        notes.picture = Self.checked(picture, known: known)
        return notes
    }

    /// "Ready for your review" or "No details provided": a verdict with no word about the work itself.
    static func fitsAnyChat(_ verdict: String) -> Bool {
        let empty = "ready for review reviewing waiting on you your choice decision approval approve await awaits awaiting needs need " +
            "pending done finished complete completed recommendation recommended made given no not nothing details detail information " +
            "provided available recorded reported included concrete progress evidence messages yet still work working task in progress underway update answer answered reply input more to the a is are of and"
        let known = Set(empty.split(separator: " ").map(String.init))
        return verdict.lowercased().split { !$0.isLetter && !$0.isNumber }.allSatisfy { known.contains(String($0)) }
    }

    private static func checked(_ picture: Picture, known: Set<String>) -> Picture {
        var picture = picture
        picture.title = plain(picture.title, 50)
        picture.unit = plain(picture.unit, 20)
        picture.rows = picture.rows.map { Picture.Row(label: plain($0.label, 32), value: $0.value, of: $0.of, ok: $0.ok) }
        guard picture.rows.allSatisfy({ !$0.label.isEmpty && numbers(in: $0.label).isSubset(of: known) }),
              numbers(in: picture.title).isSubset(of: known) else { return .none }
        switch picture.kind {
        case .none:
            return .none
        case .checks:
            // Some done and some not, or a sentence says it as well.
            let states = Set(picture.rows.compactMap(\.ok))
            guard (3...5).contains(picture.rows.count), picture.rows.allSatisfy({ $0.ok != nil }), states.count == 2
            else { return .none }
            return picture
        case .compare:
            let values = picture.rows.compactMap(\.value)
            let totals = picture.rows.compactMap(\.of)
            guard (2...4).contains(picture.rows.count), values.count == picture.rows.count,
                  totals.isEmpty || totals.count == values.count, totals.allSatisfy({ $0 > 0 }),
                  values.allSatisfy({ $0 >= 0 && known.contains(number($0)) }),
                  totals.allSatisfy({ $0 == 100 || known.contains(number($0)) }) else { return .none }
            // Lengths that look alike show nothing: the largest is at least half as long again as the smallest.
            let lengths = totals.isEmpty ? values : zip(values, totals).map { $0 / $1 }
            guard let least = lengths.min(), let most = lengths.max(), most > 0, most >= least * 1.5,
                  totals.isEmpty || most <= 1 else { return .none }
            return picture
        }
    }

    /// The numbers in a text, without thousands separators, so 1,626 and 1626 are the same.
    static func numbers(in text: String, spelledOut: Bool = false) -> Set<String> {
        let digits = text.replacingOccurrences(of: #"(?<=\d),(?=\d{3}(?!\d))"#, with: "", options: .regularExpression)
        var found = Set(digits.matches(of: #/\d+(?:\.\d+)?/#).map { String($0.output) })
        if spelledOut {
            let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
            for (index, word) in ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                                  "eleven", "twelve"].enumerated() where words.contains(word) {
                found.insert(String(index + 1))
            }
        }
        return found
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e12 ? String(Int(value)) : String(value)
    }

    private static func plain(_ text: String, _ limit: Int) -> String {
        CodexBriefRunner.tidy(text.replacingOccurrences(of: "`", with: ""), limit)
    }

    // MARK: What Codex is asked for

    static let instructions = """
    - notes: the same chat for a list the user skims, one second per chat. Only what the evidence says, with its exact numbers, names and files. Everyday words, no markdown.
      - verdict: where it stands, in 2 to 6 words, the way a colleague would say it across the desk to someone who forgot the details. A plain statement that is only true of this chat, such as "On hold, four blockers", "Pushed, not merged" or "Waiting for your 14 ratings". Name the thing it is about: "Waiting on your choice", "Ready for review" and "Recommendation made" fit any chat and say nothing; "Ten designs ready to review" says it. Always write one. While the agent works, or if the evidence is thin, say what it is working on right now, such as "Rewriting the export tests", never that it is underway or in progress. Never a question, no word in capitals unless it is a name, no nouns made from verbs such as "validation". No full stop.
      - line: the one fact to know next, at most 14 words, not repeating the verdict. If the user has to settle something, it is that. Otherwise, if something is missing or can still go wrong, it is that and not a success.
      - key: the 1 to 4 words of line that carry it, copied exactly.
      - reach: how far the work got. nothing: an answer, plan, review or recommendation. made: built or changed, but only local or a preview. pushed: on a pushed branch, not on main. live: on main, shipped or installed. It is about the work itself: filing an issue, sending a message or writing a plan about it is nothing.
      - done: up to 3 points on what was done. head: 2 to 5 words. detail: one sentence, at most 25 words, with the real names and numbers.
      - watch: up to 3 points to look out for: something open, missing, risky or untested. Same shape. stuck is true only if the work can't go on until the user, and nobody else, decides, answers or does something the evidence names. Most chats have no stuck point. Use an empty list if there is nothing.
      - picture: only if it backs up the verdict and says it faster than words; otherwise kind none, an empty title and unit, and no rows. Most chats have none. checks: 3 to 5 named parts of the work, finished ones first, ok true if finished and false if not, at least one of each. compare: the same thing measured in 2 to 4 versions, such as before and after, where the difference is large; value is the number, of its total if it has one (100 for percent), unit what is counted. Never different things side by side. Row labels: 1 to 4 words. Use null where a field doesn't apply.
      - answers: only with a stuck point: the 1 to 3 replies that would settle it, each 1 to 4 words, starting with a verb. Only options the evidence names. Otherwise empty.
      Previous notes, when given, are your own from an earlier turn: keep points that still matter, drop what is settled.
    """

    static let schema = """
    {"type":"object","additionalProperties":false,"required":["verdict","line","key","reach","done","watch","picture","answers"],
     "properties":{"verdict":{"type":"string"},"line":{"type":"string"},"key":{"type":"string"},
      "reach":{"type":"string","enum":["nothing","made","pushed","live"]},
      "done":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["head","detail"],
       "properties":{"head":{"type":"string"},"detail":{"type":"string"}}}},
      "watch":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["head","detail","stuck"],
       "properties":{"head":{"type":"string"},"detail":{"type":"string"},"stuck":{"type":"boolean"}}}},
      "picture":{"type":"object","additionalProperties":false,"required":["kind","title","unit","rows"],
       "properties":{"kind":{"type":"string","enum":["none","compare","checks"]},"title":{"type":"string"},"unit":{"type":"string"},
        "rows":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["label","value","of","ok"],
         "properties":{"label":{"type":"string"},"value":{"type":["number","null"]},"of":{"type":["number","null"]},"ok":{"type":["boolean","null"]}}}}}},
      "answers":{"type":"array","items":{"type":"string"}}}}
    """

    /// The points as Codex gets them back with the next turn.
    var background: [String: Any] {
        ["done": done.map { "\($0.head): \($0.detail)" },
         "look out for": watch.map { ($0.stuck ? "Waiting on the user. " : "") + "\($0.head): \($0.detail)" }]
    }
}
