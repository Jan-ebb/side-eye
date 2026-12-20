import Foundation

extension SelfChecks {
    static func checkCodexHistory() {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-codex-history-" + UUID().uuidString)
        try! files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let now = Int64(Date().timeIntervalSince1970)
        let old = now - 120 * 86_400
        let archived = UUID().uuidString
        let earlier = UUID().uuidString
        let terminal = UUID().uuidString
        let recent = (1...40).map { _ in UUID().uuidString }
        let rows = recent.enumerated().map { index, id in
            "('\(id)', 'Recent \(index)', \(now - Int64(index)), \((now - Int64(index)) * 1000))"
        }.joined(separator: ",")
        createFixtureDatabase(at: home.appendingPathComponent("state_6.sqlite"), sql: """
            CREATE TABLE threads (
                id TEXT PRIMARY KEY, source TEXT DEFAULT 'vscode', title TEXT, name TEXT,
                cwd TEXT DEFAULT '/tmp/harbor', updated_at INTEGER, recency_at_ms INTEGER,
                archived INTEGER DEFAULT 0, thread_source TEXT DEFAULT 'user',
                attached_thread_parent_id TEXT, preview TEXT DEFAULT 'Message'
            );
            INSERT INTO threads (id, title, updated_at, recency_at_ms) VALUES \(rows);
            INSERT INTO threads (id, title, name, updated_at, archived, thread_source) VALUES
                ('\(archived)', 'First message', '  Harbor   notes  ', \(old), 1, 'chatgpt_handoff'),
                ('\(earlier)', 'Earlier chat', '', \(old + 1), 0, NULL);
            INSERT INTO threads (id, title, source, updated_at) VALUES ('\(terminal)', 'Interactive CLI', 'cli', \(old + 2));
            INSERT INTO threads (id, title, source, thread_source, attached_thread_parent_id, preview) VALUES
                ('\(UUID().uuidString)', 'Child', 'vscode', 'user', '\(earlier)', 'Message'),
                ('\(UUID().uuidString)', 'Internal', 'vscode', 'subagent', NULL, 'Message'),
                ('\(UUID().uuidString)', 'Empty', 'vscode', 'user', NULL, ''),
                ('\(UUID().uuidString)', 'CLI', 'exec', 'user', NULL, 'Message'),
                ('bad-id', 'Invalid', 'vscode', 'user', NULL, 'Message');
            """)
        createFixtureDatabase(at: home.appendingPathComponent("thread_history_1.sqlite"), sql: """
            CREATE TABLE thread_turns (
                thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT,
                started_at INTEGER, completed_at INTEGER
            );
            INSERT INTO thread_turns VALUES ('\(recent[0])', 'turn', 1, 'completed', \(now - 5), \(now));
            """)

        let provider = CodexProvider(home: home)
        let history = provider.history()
        precondition(history.map(\.id) == (recent + [terminal, earlier, archived]).map { "codex:" + $0.lowercased() },
                     "History should include archived, old and overflow chats while keeping hidden threads out")
        precondition(history.allSatisfy { $0.status == .idle && $0.activityID == nil && $0.completedAt == nil })
        precondition(history.last?.title == "Harbor notes" && history.last?.workspace == "harbor"
                     && history.last?.route == .url("codex://threads/" + archived.lowercased())
                     && history.last?.updatedAt == Date(timeIntervalSince1970: Double(old)))
        let live = provider.scan()
        precondition(live.count == 32 && live.first?.status == .ready && live.first?.id == history.first?.id,
                     "Live discovery should still read status and limit results to the newest 32 chats")
    }
}
