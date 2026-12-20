import Foundation

extension SelfChecks {
    static func checkDesktopHistory() {
        let files = FileManager.default
        let suite = "side-eye-desktop-history-" + UUID().uuidString
        let home = files.temporaryDirectory.appendingPathComponent(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: home)
        }
        let storage = home.appending(path: "Library/Application Support/Cursor/User/globalStorage")
        let roster = home.appending(path: DesktopProvider.cursorRosterFolder)
        let grok = home.appending(path: "Library/Application Support/Grok Bot/sand-client-persistence")
        let antigravity = home.appending(path: AntigravityStore.folder)
        for folder in [storage, roster, grok, antigravity] {
            try! files.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        // More than the live limit of 60, all older than the scan window. No chat bodies on disk.
        let headers = (1...65).map { "('editor-\($0)', \($0), 0, 0, '{\"name\":\"Harbor \($0)\"}')" }
        createFixtureDatabase(at: storage.appending(path: "state.vscdb"), sql: """
            CREATE TABLE composerHeaders (composerId TEXT PRIMARY KEY, recency INTEGER, isArchived INTEGER, isSubagent INTEGER, value TEXT);
            INSERT INTO composerHeaders VALUES \(headers.joined(separator: ",")),
                ('archived', 10, 1, 0, '{"name":"Lantern count","hasPendingPlan":true}'),
                ('draft', 10, 0, 0, '{"isDraft":true}'), ('helper', 10, 0, 1, '{}');
            CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO ItemTable VALUES ('glass.lastSignedInAuthId', 'example'),
                ('cloudAgentRepository.agents.example', '[
                    {"bcId":"cloud","isArchived":true,"updatedAt":100},
                    {"bcId":"killed","isKilled":true,"updatedAt":100}]');
            """)
        let key = Array("_\(DesktopProvider.cursorRosterOrigin)".utf8) + [0, 1] + Array(DesktopProvider.cursorRosterKey.utf8)
        let value = """
            example
            {"snapshot":{"agents":[
                {"sessionId":"editor-1","title":"Updated title","status":"running","updatedAtMs":200,"workspace":"/tmp/harbor"},
                {"sessionId":"cloud-2","title":"Buoys","hostId":"cloud","archived":true,"updatedAtMs":100},
                {"sessionId":"worker","parentId":"editor-1","updatedAtMs":200},
                {"sessionId":"external","source":"third_party","updatedAtMs":200}]}}
            """
        try! Data(fixtureLevelLog([(1, [(key, [1] + Array(value.utf8))])])).write(to: roster.appending(path: "000001.log"))

        let slot = DesktopProvider.grokBlobName("sand.client.slice.client-meta.account-slot")
        let agents = DesktopProvider.grokBlobName("sand.client.slice.account.example.roster.last-roster")
        try! Data(#"{"value":"example"}"#.utf8).write(to: grok.appending(path: slot))
        try! Data("""
            {"value":{"rows":[{"id":"chart","title":"Chart","lastActivityAt":100,"hasUnread":true,"lastMessageId":"reply"},
            {"id":"hidden","isHiddenFromSidebar":true},{"id":"gone","isRemovedFromSidebar":true}]}}
            """.utf8).write(to: grok.appending(path: agents))

        // Include the oldest archived chat beyond the live cap. A helper or malformed row stays out.
        let count = AntigravityStore.maximumChats + 1
        func id(_ index: Int) -> String { String(format: "0a6f1c2e-0000-4000-8000-%012d", index) }
        func part(_ number: Int, _ data: [UInt8]) -> [UInt8] {
            fixtureVarint(number << 3 | 2) + fixtureVarint(data.count) + data
        }
        func flag(_ number: Int) -> [UInt8] { fixtureVarint(number << 3) + [1] }
        func row(_ index: Int, _ summary: [UInt8]) -> String {
            let hex = summary.map { String(format: "%02x", $0) }.joined()
            return "('\(id(index))', \(index), X'\(hex)')"
        }
        var rows = (0..<count).map { index -> String in
            let title = part(1, Array("Pier \(index)".utf8))
            let modified = part(3, flag(1))
            let archived = index == 0 ? part(15, flag(4)) : []
            return row(index, title + modified + archived)
        }
        let parent = part(5, Array(id(0).utf8))
        rows.append(row(count, part(1, Array("Helper".utf8)) + part(17, parent)))
        rows.append(row(count + 1, [0xff]))
        createFixtureDatabase(at: antigravity.appending(path: "conversation_summaries.db"), sql: """
            CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, last_modified_time INTEGER, raw_summary BLOB);
            INSERT INTO conversation_summaries VALUES \(rows.joined(separator: ","));
            """)

        let provider = DesktopProvider(home: home, defaults: defaults, cursorIsOpen: {
            preconditionFailure("History should not check for a live Cursor process")
        })
        let history = Dictionary(uniqueKeysWithValues: provider.history().map { ($0.id, $0) })
        precondition(history.values.allSatisfy { $0.status == .idle && $0.completedAt == nil && $0.activityID == nil })
        precondition(history.values.filter { $0.source == .cursor }.count == 68
                     && history["cursor:editor-1"]?.title == "Updated title" && history["cursor:editor-1"]?.workspace == "harbor"
                     && history["cursor:archived"]?.route == .url("cursor://anysphere.cursor-deeplink/agent?id=archived")
                     && history["cursor:cloud"]?.title == "Cursor cloud agent"
                     && history["cursor:cloud-2"]?.route == .url("cursor://anysphere.cursor-deeplink/background-agent?bcId=cloud-2"))
        precondition(history.values.filter { $0.source == .grok }.map(\.route) == [.url("grokbot://app/v1/agent?id=chart")])
        precondition(history.values.filter { $0.source == .antigravity }.count == count
                     && history["antigravity:" + id(0)]?.route == .antigravity(chat: id(0)))
        precondition(DesktopProvider(home: home, defaults: defaults, cursorIsOpen: { false }).scan().isEmpty,
                     "Historical chats should remain outside the live scan")
        for source in [Source.cursor, .grok, .antigravity] { defaults.set(false, forKey: source.enabledKey) }
        precondition(provider.history().isEmpty, "Search should respect each app's off switch")
    }
}
