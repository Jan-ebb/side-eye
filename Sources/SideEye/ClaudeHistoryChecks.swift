import Foundation

extension SelfChecks {
    static func checkClaudeHistory() {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-claude-" + UUID().uuidString)
        let config = home.appendingPathComponent("custom-config")
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/team")
        let project = config.appendingPathComponent("projects/-tmp-harbor")
        try! files.createDirectory(at: desktop, withIntermediateDirectories: true)
        try! files.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let desktopID = UUID().uuidString
        let indexedID = UUID().uuidString
        let closedID = UUID().uuidString
        let renamedID = UUID().uuidString
        try! Data("""
            {"title":"Tide charts","isArchived":true,"cliSessionId":"\(desktopID)","lastTurnEdgeAt":1600000000000,
             "originCwd":"/tmp/harbor"}
            """.utf8).write(to: desktop.appendingPathComponent("local_harbor.json"))
        try! Data("invalid".utf8).write(to: desktop.appendingPathComponent("local_invalid.json"))
        try! Data("""
            {"entries":[{"sessionId":"\(indexedID)","projectPath":"/tmp/harbor","summary":"Boat names"},
                        {"sessionId":"\(renamedID)","projectPath":"/tmp/harbor","summary":"Old name"},
                        {"sessionId":"\(UUID().uuidString)","projectPath":"/tmp/harbor","summary":"Removed chat"}]}
            """.utf8).write(to: project.appendingPathComponent("sessions-index.json"))

        let prompt = """
            {"type":"user","isMeta":true,"message":{"content":"Ignore this"}}
            {"type":"user","cwd":"/tmp/harbor","message":{"content":[{"type":"text","text":"Map the docks"}]}}
            {"type":"assistant","message":{"content":"An answer"}}
            """
        for id in [desktopID, indexedID, closedID, "agent-child"] {
            try! Data(prompt.utf8).write(to: project.appendingPathComponent(id + ".jsonl"))
        }
        let renamed = prompt + "\n" + String(repeating: "x", count: 100_000) +
            "\n{\"type\":\"custom-title\",\"customTitle\":\"Night sailing\"}\n"
        try! Data(renamed.utf8).write(to: project.appendingPathComponent(renamedID + ".jsonl"))
        try! files.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                 ofItemAtPath: project.appendingPathComponent(renamedID + ".jsonl").path)
        let sidechain = #"{"type":"user","cwd":"/tmp/harbor","isSidechain":true,"message":{"content":"Child"}}"#
        try! Data(sidechain.utf8).write(to: project.appendingPathComponent(UUID().uuidString + ".jsonl"))
        let rows = ClaudeProvider(home: home, config: config).history()
        precondition(rows.count == 4 && rows.allSatisfy { $0.status == .idle && $0.workspace == "harbor" },
                     "Only saved top-level chats should appear, once each and without live state")
        let saved = rows.first { $0.id == "claude:local_harbor" }
        precondition(saved?.title == "Tide charts" && saved?.updatedAt == Date(timeIntervalSince1970: 1_600_000_000)
                     && saved?.route == .url("claude://code/continue?session=local_harbor"),
                     "An old Desktop chat should keep its deep link and suppress its CLI duplicate")
        let closed = rows.first { $0.id == "claude:" + closedID }
        precondition(closed?.route == .claude(sessionID: closedID, directory: "/tmp/harbor", tty: nil)
                     && closed?.title == "Map the docks"
                     && rows.first { $0.id == "claude:" + indexedID }?.title == "Boat names"
                     && rows.first { $0.id == "claude:" + renamedID }?.title == "Night sailing",
                     "Search must find indexed, unindexed and renamed terminal chats")

        // Side chats, forks and sessions another chat started say where they came from, in any shape.
        // One cut loose from that chat counts as a chat of its own, and so does one with an empty origin.
        let childTranscript = UUID().uuidString
        for (name, origin) in [
            ("side", #""spawnedFrom":{"sessionId":"local_harbor","btw":true},"cliSessionId":"\#(childTranscript)""#),
            ("fork", #""forkedFromSessionId":"local_harbor""#),
            ("reshaped", #""spawnedFrom":"local_harbor","lineageDetached":false"#),
            ("detached", #""spawnedFrom":{"sessionId":"local_harbor"},"lineageDetached":true"#),
            ("plain", #""spawnedFrom":null,"forkedFromSessionId":null"#),
        ] {
            try! Data(#"{"title":"Harbor \#(name)","cwd":"/tmp/harbor",\#(origin)}"#.utf8)
                .write(to: desktop.appendingPathComponent("local_\(name).json"))
        }
        try! Data(prompt.utf8).write(to: project.appendingPathComponent(childTranscript + ".jsonl"))
        let related = ClaudeProvider(home: home, config: config).history()
        let subchats = related.filter { $0.isSubchat == true }
        precondition(Set(subchats.map(\.id)) == ["claude:local_side", "claude:local_fork", "claude:local_reshaped"]
                     && related.count == 9 && !related.contains { $0.id == "claude:" + childTranscript },
                     "Subchats must be told apart, and their transcripts must not list them a second time")

        let suite = "side-eye.subchat-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        func live(_ id: String, subchat: Bool?) -> Session {
            Session(id: id, source: .claude, title: "Harbor", status: .needsInput, updatedAt: now,
                    route: .url("claude://code"), isSubchat: subchat)
        }
        MainActor.assumeIsolated {
            let store = SessionStore(defaults: defaults)
            store.chatHistory = ChatHistory { _ in related }
            @MainActor func found() -> Set<String> {
                store.searchHistory("harbor", in: .board, refresh: true)
                let end = Date().addingTimeInterval(5)
                while store.searchingHistory(in: .board), Date() < end {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                return Set(store.historyMatches(in: .board).map(\.id))
            }
            store.ingest([], now: now)
            var alerts: [String] = []
            store.onAttention = { alerts += $0.map(\.id) }
            store.ingest([live("parent", subchat: nil), live("child", subchat: true)], now: now)
            precondition(!store.showsSubchats && store.rows.map(\.id) == ["parent"] && store.attentionCount == 1
                         && alerts == ["parent"], "Subchats must stay out of the list, the count and nudges by default")
            precondition(found() == Set(related.map(\.id)).subtracting(subchats.map(\.id)),
                         "Search must leave subchats out by default")
            store.setShowsSubchats(true)
            precondition(Set(store.rows.map(\.id)) == ["parent", "child"] && found() == Set(related.map(\.id))
                         && SessionStore(defaults: defaults).showsSubchats, "The setting must bring subchats back and be kept")
            store.setShowsSubchats(false)
            precondition(store.rows.map(\.id) == ["parent"], "Switching it off must take them out at once")
        }

        // Check the exact command without launching Terminal or Claude.
        let executable = URL(fileURLWithPath: "/Applications/Example CLI/claude")
        func command(_ directory: String, id: String = closedID) -> String? {
            ClaudeProvider.resumeCommand(sessionID: id, directory: directory, executable: executable)
        }
        precondition(command("/tmp/boat's $(echo x)") ==
                     "cd -- '/tmp/boat'\"'\"'s $(echo x)' && exec '/Applications/Example CLI/claude' --resume '\(closedID)'")
        precondition(command("relative") == nil && command("/tmp/x\nwhoami") == nil && command("/tmp/\u{1B}") == nil
                     && command("/tmp", id: closedID + "; echo x") == nil,
                     "Resume must reject unsafe paths and non-UUID session IDs")
    }
}
