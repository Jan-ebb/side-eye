import Foundation

/// A board card has room for the topic and one update. The column already says whether the agent
/// is working, waiting or done, so only show an update when it tells the reader something more.
struct BoardCardCopy {
    let title: String
    let update: String?
    var searchText: String { [title, update].compactMap { $0 }.joined(separator: " ") }

    init(row: SessionRow, brief: ChatBrief?, now: Date = .now) {
        let session = row.session
        let original = session.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: #"^/goal\s+"#, with: "", options: .regularExpression)
        let summary = session.stateSummary
        var headline = brief?.headline
        // Older briefs sometimes cut a local summary at a character limit, even in the middle of a word.
        if let short = headline, let summary, summary.count > short.count,
           short.count >= 40 || short.hasSuffix("…"),
           summary.hasPrefix(short.trimmingCharacters(in: CharacterSet(charactersIn: "…"))) {
            headline = summary
        }
        // A live summary can advance several times while a long-running turn keeps one brief.
        let preferLive = session.status == .working && brief.map {
            now.timeIntervalSince($0.updated) >= CodexBriefs.workingInterval
        } == true
        let decision = session.status == .needsInput ? brief?.soWhat : nil
        let candidates = preferLive ? [summary, headline, brief?.now] : [headline, brief?.now, summary, decision]
        let subject = [brief?.topic, original].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !Self.isPlaceholder($0, session: session) }
            ?? candidates.lazy.compactMap { Self.detail($0, beyond: original) }.first
            ?? (original.isEmpty || Self.isTurnNotice(original) ? "Untitled chat" : original)
        title = subject
        update = candidates.lazy.compactMap { Self.detail($0, beyond: subject) }.first
    }

    private static func isPlaceholder(_ text: String, session: Session) -> Bool {
        let lower = text.lowercased()
        return ["", "untitled", "untitled chat", "new chat", "new conversation"].contains(lower)
            || lower == session.source.name.lowercased() || lower == session.workspace?.lowercased()
            || LocalSummaryEngine.addsNothing(to: "ok okay", text) || isTurnNotice(text)
    }

    private static func isTurnNotice(_ text: String) -> Bool {
        text.localizedCaseInsensitiveContains("turn")
            && LocalSummaryEngine.addsNothing(to: "assistant reports has finished completed turn", text)
    }

    static func detail(_ raw: String?, beyond topic: String) -> String? {
        guard let raw else { return nil }
        var text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // A useful clause can follow a generic completion notice in an already cached brief.
        let actor = #"(?:the )?(?:agent|assistant|codex|claude(?: code)?|cursor|grok(?: bot)?|antigravity)"#
        let completion = #"(?:has )?(?:finished|completed)(?: (?:its |the )?(?:latest )?turn)?"#
        let finished = #"(?i)^(?:\#(actor) )?\#(completion)(?:[.;,:—] *(?:and |but )?| (?:and|but|with) )"#
        let working = #"(?i)^\#(actor) is (?:now )?(?=\w+ing\b)"#
        if let lead = text.range(of: finished, options: .regularExpression)
            ?? text.range(of: working, options: .regularExpression) {
            let rest = text[lead.upperBound...]
            text = rest.prefix(1).uppercased() + rest.dropFirst()
        }
        guard !text.isEmpty, !LocalSummaryEngine.addsNothing(to: topic, text) else { return nil }
        let generic = "assistant reports has finished completed done turn waiting you your input needs review read idle " +
            "open respond pending nothing new since last no action needed required do now further"
        guard !LocalSummaryEngine.addsNothing(to: generic, text) else { return nil }
        return text
    }
}
