import Foundation

/// The provider catalogs can be much larger than a live scan. Read them only for a search, away
/// from both the main actor and the scanner's four-second loop. No summaries or briefs are requested.
actor ChatHistory {
    enum Place { case sidebar, cockpit, board }

    struct Scope: Equatable {
        let sources: Set<Source>
        let automationRuns: Bool
        let subchats: Bool
    }

    private struct Document {
        let session: Session
        let text: String

        init(_ session: Session) {
            self.session = session
            text = [session.title, session.source.name, session.detail, session.repository ?? ""]
                .joined(separator: " ")
        }
    }

    private let load: @Sendable (Scope) -> [Session]
    private var documents: [Document] = []
    private var scope: Scope?
    private var loadedAt = Date.distantPast

    init(load: @escaping @Sendable (Scope) -> [Session] = { scope in
        var sessions: [Session] = []
        if scope.sources.contains(.codex) {
            sessions += CodexProvider().history(includeAutomationRuns: scope.automationRuns)
        }
        if scope.sources.contains(.claude) { sessions += ClaudeProvider().history() }
        sessions += DesktopProvider().history()
        return sessions
    }) {
        self.load = load
    }

    func matches(_ query: String, in scope: Scope) -> [SessionRow] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty, !Task.isCancelled else { return [] }
        // Finish an in-flight read even when another letter arrives. The next query reuses it.
        if self.scope != scope || Date().timeIntervalSince(loadedAt) >= 60 {
            var unique: [String: Session] = [:]
            for session in load(scope) where scope.sources.contains(session.source)
                && (scope.automationRuns || session.isAutomationRun != true)
                && (scope.subchats || session.isSubchat != true) {
                if let prior = unique[session.id], prior.updatedAt >= session.updatedAt { continue }
                unique[session.id] = session
            }
            documents = unique.values.map(Document.init)
            self.scope = scope
            loadedAt = Date()
        }

        var matches: [(score: Int, session: Session)] = []
        for document in documents {
            if Task.isCancelled { return [] }
            guard terms.allSatisfy({ document.text.localizedStandardContains($0) }) else { continue }
            matches.append((SessionStore.matchScore(document.session.title, terms: terms), document.session))
        }
        matches.sort { a, b in
            if a.score != b.score { return a.score < b.score }
            if a.session.updatedAt != b.session.updatedAt { return a.session.updatedAt > b.session.updatedAt }
            return a.session.id < b.session.id
        }
        return matches.map { SessionRow(session: $0.session, needsReview: false, isHistorical: true) }
    }
}
