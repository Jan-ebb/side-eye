import AppKit
import CryptoKit
import SQLite3

@MainActor
enum SelfChecks {
    static func run() {
        let store = SessionStore(defaults: nil)
        var alerts: [Session] = []
        store.onAttention = { alerts += $0 }
        let now = Date()
        let current = sample("codex", .codex, "Sidebar keyboard flow", .working, now)
        let other = sample("cursor", .cursor, "Export bug", .ready, now)
        let blocked = sample("claude", .claude, "Repository cleanup", .needsInput, now)
        store.ingest([current, other, blocked])
        precondition(alerts.isEmpty, "Startup should not show nudges for existing items")
        precondition(store.attentionCount == 2 && store.nextAttention()?.id == blocked.id)

        let ready = sample("codex", .codex, "Sidebar keyboard flow", .ready, now, activityID: "turn-1")
        store.ingest([ready, other, blocked])
        precondition(alerts.map(\.id) == [current.id])
        precondition(store.rows.first { $0.id == current.id }?.statusLabel == "Review")
        store.acknowledge(ready)
        store.ingest([ready, other, blocked])
        precondition(alerts.count == 1 && store.attentionCount == 2)
        precondition(store.rows.first { $0.id == current.id }?.statusLabel == "Read")
        store.markUnread(ready)
        precondition(store.rows.first { $0.id == current.id }?.isManuallyUnread == true)
        precondition(store.rows.first { $0.id == current.id }?.statusLabel == "Review")
        store.markRead(ready)
        precondition(store.rows.first { $0.id == current.id }?.statusLabel == "Read" && alerts.count == 1)

        let next = sample("codex", .codex, "Sidebar keyboard flow", .ready, now, activityID: "turn-2")
        store.ingest([next, other, blocked])
        precondition(alerts.count == 2 && store.attentionCount == 3)
        store.hide(next)
        store.ingest([next, other, blocked])
        precondition(store.rows.count == 2 && store.hiddenCount == 1)
        precondition(store.undoHide() && store.rows.count == 3)

        store.setQuery("cursor export")
        precondition(store.shownRows.map(\.id) == [other.id] && store.selectedID == other.id)
        precondition(store.session(in: 1)?.id == other.id && store.session(in: 2) == nil)
        store.setQuery("none")
        precondition(store.shownRows.isEmpty && store.selectedID == nil)
        store.setQuery("")
        precondition(store.shownRows.count == 3)

        let extra = sample("extra", .grok, "Extra session", .idle, now)
        store.ingest([next, blocked, extra])
        precondition(store.rows.contains { $0.id == other.id }, "A single missed scan should retain the row")
        var lateSummary = next
        lateSummary.stateSummary = "The keyboard flow passed its checks."
        let alertCount = alerts.count
        store.applySummaries(from: [lateSummary])
        precondition(store.rows.first { $0.id == next.id }?.session.stateSummary == lateSummary.stateSummary)
        precondition(store.rows.contains { $0.id == other.id } && alerts.count == alertCount,
                     "A summary update should neither consume a missing scan nor replay a nudge")
        var priorSummary = ready
        priorSummary.stateSummary = "An older turn completed."
        store.applySummaries(from: [priorSummary])
        precondition(store.rows.first { $0.id == next.id }?.session.stateSummary == lateSummary.stateSummary)
        store.ingest([next, blocked, extra])
        precondition(!store.rows.contains { $0.id == other.id })

        let beta = sample("beta", .grok, "Filtered beta", .idle, now)
        let gamma = sample("gamma", .grok, "Filtered gamma", .idle, now)
        let delta = sample("delta", .grok, "Filtered delta", .idle, now)
        store.ingest([next, blocked, extra, beta, gamma, delta])
        store.setQuery("filtered")
        let first = store.shownRows[0].session
        let second = store.shownRows[1].id
        store.hide(first)
        precondition(store.selectedID == second, "Remove should select the next filtered row")
        precondition(store.session(in: 1)?.id == second, "Filtered results should renumber after archive")

        var read = sample("read", .codex, "Already reviewed", .ready, now, activityID: "turn")
        read.reviewedBySource = true
        let previousAlerts = alerts.count
        store.ingest([read])
        precondition(store.rows.first(where: { $0.id == read.id })?.needsReview == false)
        precondition(alerts.count == previousAlerts)

        let many = (1...13).map {
            sample("many-\($0)", .codex, "Session \($0)", .idle, now.addingTimeInterval(-Double($0)))
        }
        let crowded = SessionStore(defaults: nil)
        crowded.ingest(many)
        precondition(crowded.rows.count == 13)
        precondition(crowded.shownRows.isEmpty && crowded.sidebarItems.isEmpty, "Idle chats stay out of the Inbox")
        crowded.setQuery("Session")
        precondition(Shortcut.numbers.compactMap { crowded.session(in: $0)?.id } == many.prefix(9).map(\.id),
                     "Search should find idle chats")
        precondition(crowded.session(in: 10)?.id == "many-10")
        crowded.numberEntry = ""
        crowded.appendJumpDigit("1")
        crowded.appendJumpDigit("2")
        precondition(crowded.enteredSession?.id == "many-12")
        precondition(crowded.rows.first?.statusLabel == "Idle")
        crowded.setQuery("session 13")
        precondition(crowded.shownRows.map(\.id) == ["many-13"])
        precondition(crowded.session(in: 1)?.id == "many-13" && crowded.session(in: 2) == nil)
        precondition(crowded.numberEntry == "" && crowded.selectedID == "many-13")

        checkAttentionFilters(now: now)
        checkCompletionNudges(now: now)
        checkAttentionMarkers(now: now)
        checkClosingQuestions(now: now)
        checkLater(now: now)
        checkLaterReturns(now: now)
        checkArchive(now: now)
        checkSearchFindsArchive(now: now)
        checkCodexHistory()
        checkClaudeHistory()
        checkDesktopHistory()
        checkHistorySearch(now: now)
        checkArchiveReturns(now: now)
        checkGrouping(now: now)
        checkPalette(now: now)
        checkCockpit(now: now)
        checkListScroll()
        checkGrokWorking(now: now)
        checkLegacyMigration()
        checkClosedCodexDatabases(now: now)
        checkDetailLines(now: now)
        checkCursorRoster(now: now)
        checkAntigravity(now: now)
        checkAntigravityLaunchEvents()
        checkOpenAtLogin()
        checkSummaryNote(now: now)
        checkUpdates(now: now)
        checkMarks(now: now)
        checkPointerTracker(now: now)
        checkMoreMenu()
        checkUsage(now: now)
        checkIdleCost()
        checkSummaryModelDownload()
        checkFirstLaunch()

        let ordered = SessionStore(defaults: nil)
        let older = sample("older", .codex, "Older completion", .ready, now,
                           completedAt: now.addingTimeInterval(-3_600))
        let newer = sample("newer", .cursor, "Newer completion", .ready, now.addingTimeInterval(-600),
                           completedAt: now.addingTimeInterval(-600))
        ordered.ingest([older, newer, blocked])
        precondition(ordered.rows.map(\.id) == ["newer", "older", blocked.id],
                     "Completion order should win over last activity")
        precondition(ordered.shownRows.map(\.id) == [blocked.id, newer.id, older.id],
                     "Only the next action should move ahead of completion order")
        precondition((1...3).compactMap { ordered.session(in: $0)?.id } == ordered.shownRows.map(\.id),
                     "Number shortcuts should follow the displayed rows from the top")
        precondition(ordered.nextAttention()?.id == blocked.id, "Input requests should stay first in the attention queue")

        let finished = sample("older", .codex, "Finished again", .ready, now, activityID: "turn-2", completedAt: now)
        ordered.ingest([finished, newer, blocked])
        precondition(ordered.session(in: 2)?.id == finished.id && ordered.session(in: 3)?.id == newer.id,
                     "A new completion should change its shortcut to match its new row")
        ordered.hide(finished)
        precondition(ordered.session(in: 2)?.id == newer.id)
        precondition(ordered.undoHide() && ordered.session(in: 2)?.id == finished.id)

        let running = sample("older", .codex, "Running another turn", .working, now.addingTimeInterval(1))
        ordered.ingest([running, newer, blocked])
        precondition(ordered.rows.first?.session.completedAt == now,
                     "Starting another turn should preserve the last known completion time")

        let grokScope = SessionStore(defaults: nil)
        let main = sample("grok:main", .grok, "Main", .idle, now)
        let child = sample("grok:child", .grok, "Child", .idle, now)
        grokScope.ingest([main, child, newer])
        grokScope.toggleGrokMain(id: main.id)
        grokScope.setGrokMainOnly(true)
        precondition(Set(grokScope.rows.map(\.id)) == [main.id, newer.id])
        precondition(Set(grokScope.availableGrokAgents.map(\.id)) == [main.id, child.id])
        grokScope.setGrokRoster([GrokAgent(id: "grok:old", title: "Old agent"), GrokAgent(id: main.id, title: "Main")])
        grokScope.hide(main)
        precondition(grokScope.availableGrokAgents.map(\.id) == [child.id, main.id, "grok:old"],
                     "Settings should offer archived agents and agents with no recent chat")
        grokScope.setGrokMain(id: "grok:old", isMain: true)
        precondition(grokScope.mainGrokIDs == [main.id, "grok:old"], "Several agents can be main at once")
        grokScope.setGrokMain(id: "grok:old", isMain: false)
        precondition(grokScope.restoreArchived(main))

        let agents = SessionStore(defaults: nil)
        let firstAgent = GrokAgent(id: "grok:first", title: "First")
        let secondAgent = GrokAgent(id: "grok:second", title: "Second", createdAt: now)
        let thirdAgent = GrokAgent(id: "grok:third", title: "Third", createdAt: now)
        agents.setGrokRoster([firstAgent])
        agents.setGrokMain(id: firstAgent.id, isMain: true)
        agents.setGrokMainOnly(true)
        precondition(agents.mainGrokIDs == [firstAgent.id], "The first roster is the baseline; nothing in it is new")
        agents.setGrokRoster([firstAgent, secondAgent])
        precondition(agents.mainGrokIDs == [firstAgent.id, secondAgent.id],
                     "An agent created later should be shown by itself while only main agents are shown")
        agents.setIncludesNewGrokAgents(false)
        agents.setGrokRoster([firstAgent, secondAgent, thirdAgent])
        precondition(!agents.mainGrokIDs.contains(thirdAgent.id)
                     && agents.availableGrokAgents.contains { $0.id == thirdAgent.id && $0.isNew(now: now) }
                     && !firstAgent.isNew(now: now),
                     "With the option off a new agent stays hidden but is offered, marked new")
        agents.ingest([sample(firstAgent.id, .grok, "First", .working, now), sample(thirdAgent.id, .grok, "Third", .idle, now),
                       sample("codex-chat", .codex, "Codex chat", .idle, now)], now: now)
        precondition(agents.foundCount(for: .grok) == 2 && agents.foundCount(for: .grok, mainOnly: true) == 1
                     && agents.foundCount(for: .codex) == 1 && agents.foundCount(for: .cursor) == 0
                     && agents.lastScan == now,
                     "Settings should be able to say what the last scan found for each app")
        grokScope.onAttention = { _ in preconditionFailure("Filtered Grok chats should stay out of the review queue") }
        grokScope.ingest([main, sample(child.id, .grok, child.title, .ready, now), newer])
        precondition(grokScope.nextAttention()?.id == newer.id && grokScope.count(for: .toReview) == 1)
        grokScope.setGrokMainOnly(false)
        precondition(grokScope.rows.contains { $0.id == child.id } && grokScope.count(for: .toReview) == 2)

        let age = SessionStore(defaults: nil)
        let quiet = sample("quiet", .grok, "Quiet session", .idle, now.addingTimeInterval(-8 * 3600 + 2))
        let oldWorking = sample("working", .codex, "Still working", .working, quiet.updatedAt)
        let oldInput = sample("input", .claude, "Still waiting for input", .needsInput, quiet.updatedAt)
        age.ingest([quiet, oldWorking, oldInput], now: now)
        precondition(age.rows.first { $0.id == quiet.id }?.statusLabel == "Idle")
        age.ingest([quiet, oldWorking, oldInput], now: now.addingTimeInterval(3))
        precondition(age.rows.first { $0.id == quiet.id }?.statusLabel == "Inactive")
        precondition(age.rows.first { $0.id == oldWorking.id }?.statusLabel == "Working")
        precondition(age.rows.first { $0.id == oldInput.id }?.statusLabel == "Needs you")
        checkRailPlacement()
        checkCodexAutomationVisibility(now: now)
        print("Session checks passed (attention, Later, Archive, search, layouts, completion order, grouping, shortcuts, status age, Grok scope and summaries).")
        print("Rail placement checks passed.")
        print("Codex automation visibility checks passed.")
    }

    private static func checkCodexAutomationVisibility(now: Date) {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-codex-fixture-" + UUID().uuidString, isDirectory: true)
        let desktop = home.appendingPathComponent("sqlite", isDirectory: true)
        try! files.createDirectory(at: desktop, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let regular = "00000000-0000-4000-8000-000000000001"
        let heartbeat = "00000000-0000-4000-8000-000000000002"
        let followUp = "00000000-0000-4000-8000-000000000003"
        let standalone = "00000000-0000-4000-8000-000000000004"
        let fallback = "00000000-0000-4000-8000-000000000005"
        let unrelated = "00000000-0000-4000-8000-000000000006"
        let seconds = Int64(now.timeIntervalSince1970)
        let recency = seconds * 1000
        createFixtureDatabase(at: home.appendingPathComponent("state_5.sqlite"), sql: """
            CREATE TABLE threads (
                id TEXT PRIMARY KEY, source TEXT, title TEXT, cwd TEXT, updated_at INTEGER,
                archived INTEGER, thread_source TEXT, recency_at_ms INTEGER,
                attached_thread_parent_id TEXT, preview TEXT
            );
            INSERT INTO threads VALUES
                ('\(regular)', 'vscode', 'Regular chat', '/tmp', \(seconds), 0, 'user', \(recency), NULL, 'Regular'),
                ('\(heartbeat)', 'vscode', 'Heartbeat', '/tmp', \(seconds), 0, 'user', \(recency), NULL, 'Heartbeat'),
                ('\(followUp)', 'vscode', 'Manual follow-up', '/tmp', \(seconds), 0, 'user', \(recency), NULL, 'Follow-up'),
                ('\(standalone)', 'exec', 'Standalone run', '/tmp', \(seconds), 0, 'automation', \(recency), NULL, 'Run'),
                ('\(fallback)', 'vscode', 'Projected heartbeat', '/tmp', \(seconds), 0, 'user', \(recency), NULL, 'Projected'),
                ('\(unrelated)', 'exec', 'Unrelated CLI execution', '/tmp', \(seconds), 0, 'user', \(recency), NULL, 'CLI');
            """)
        let envelope = "<heartbeat>\n  <automation_id>fixture</automation_id>\n  <current_time_iso>2026-01-01T00:00:00.000Z</current_time_iso>\n  <instructions>\nCheck the fixture.\n  </instructions>\n</heartbeat>\n"
        let envelopeItem = "json_object('content', json_array(json_object('type', 'text', 'text', '\(envelope)')))"
        let manualItem = "json_object('content', json_array(json_object('type', 'text', 'text', 'Continue the chat.')))"
        createFixtureDatabase(at: home.appendingPathComponent("thread_history_1.sqlite"), sql: """
            CREATE TABLE thread_turns (
                thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, started_at INTEGER,
                completed_at INTEGER, first_user_item_id TEXT, PRIMARY KEY (thread_id, turn_id)
            );
            CREATE TABLE thread_items (
                thread_id TEXT, turn_id TEXT, item_id TEXT, item_type TEXT, item_json TEXT,
                PRIMARY KEY (thread_id, turn_id, item_id)
            );
            INSERT INTO thread_turns VALUES
                ('\(regular)', 'manual', 1, 'completed', \(seconds - 2), \(seconds), 'first'),
                ('\(heartbeat)', 'heartbeat', 1, 'completed', \(seconds - 2), \(seconds), 'first'),
                ('\(followUp)', 'heartbeat', 1, 'completed', \(seconds - 30), \(seconds - 20), 'first'),
                ('\(followUp)', 'manual', 2, 'completed', \(seconds - 2), \(seconds), 'first'),
                ('\(standalone)', 'run', 1, 'completed', \(seconds - 2), \(seconds), 'first'),
                ('\(fallback)', 'heartbeat', 1, 'completed', \(seconds - 2), \(seconds), 'not-projected-yet');
            INSERT INTO thread_items VALUES
                ('\(regular)', 'manual', 'first', 'userMessage', \(manualItem)),
                ('\(heartbeat)', 'heartbeat', 'first', 'userMessage', \(envelopeItem)),
                ('\(followUp)', 'heartbeat', 'first', 'userMessage', \(envelopeItem)),
                ('\(followUp)', 'manual', 'first', 'userMessage', \(manualItem));
            """)
        createFixtureDatabase(at: desktop.appendingPathComponent("codex.db"), sql: """
            CREATE TABLE automation_runs (thread_id TEXT PRIMARY KEY);
            CREATE TABLE automations (id TEXT PRIMARY KEY, target_thread_id TEXT, kind TEXT, last_run_at INTEGER);
            INSERT INTO automation_runs VALUES ('\(standalone)');
            INSERT INTO automations VALUES
                ('fixture', '\(followUp)', 'heartbeat', \((seconds - 2) * 1000)),
                ('fallback', '\(fallback)', 'heartbeat', \((seconds - 2) * 1000));
            """)

        let provider = CodexProvider(home: home)
        let manualIDs = Set([regular, followUp].map { "codex:" + $0 })
        let automationIDs = Set([heartbeat, standalone, fallback].map { "codex:" + $0 })
        let hidden = provider.scan()
        let included = provider.scan(includeAutomationRuns: true)
        precondition(Set(hidden.map(\.id)) == manualIDs && hidden.allSatisfy { $0.isAutomationRun != true },
                     "The default scan must preserve regular and manual follow-up chats")
        precondition(Set(included.filter { $0.isAutomationRun == true }.map(\.id)) == automationIDs,
                     "Opt-in must identify heartbeat envelopes, standalone records and missing-item fallback")
        precondition(Set(included.map(\.id)) == manualIDs.union(automationIDs))
        precondition(Set(provider.scan().map(\.id)) == manualIDs, "Disabling automation runs must apply on the next scan")

        precondition(Set(provider.history().map(\.id)) == manualIDs &&
                     Set(provider.history(includeAutomationRuns: true).filter { $0.isAutomationRun == true }.map(\.id)) == automationIDs,
                     "History must respect the same automation setting as live scans")

        let store = SessionStore(defaults: nil)
        store.ingest(hidden, now: now)
        var alerts: [String] = []
        store.onAttention = { alerts += $0.map(\.id) }
        store.ingest(included, now: now)
        precondition(!store.showsAutomationRuns && Set(store.rows.map(\.id)) == manualIDs)
        precondition(store.attentionCount == 2 && store.count(for: .toReview) == 2 && store.session(in: 3) == nil)
        precondition(store.nextAttention()?.isAutomationRun != true && alerts.isEmpty,
                     "Hidden runs must stay out of the attention queue and never nudge")
        store.setShowsAutomationRuns(true)
        precondition(store.attentionCount == 5 && Set(store.rows.map(\.id)) == manualIDs.union(automationIDs) && alerts.isEmpty)
        store.selectedID = "codex:" + heartbeat
        store.setShowsAutomationRuns(false)
        precondition(store.attentionCount == 2 && manualIDs.contains(store.selectedID ?? "") && alerts.isEmpty,
                     "Disabling automation runs must remove visible rows and reconcile selection immediately")
    }

    /// Codex removes a database's "-wal" and "-shm" files when it closes it, which it does to its turn
    /// history whenever it goes quiet. Its chats must keep their status then.
    private static func checkClosedCodexDatabases(now: Date) {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-codex-closed-" + UUID().uuidString, isDirectory: true)
        try! files.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let finished = "00000000-0000-4000-8000-000000000011"
        let stopped = "00000000-0000-4000-8000-000000000012"
        let seconds = Int64(now.timeIntervalSince1970)
        let state = home.appendingPathComponent("state_5.sqlite")
        let history = home.appendingPathComponent("thread_history_1.sqlite")
        createFixtureDatabase(at: state, sql: """
            PRAGMA journal_mode = WAL;
            CREATE TABLE threads (
                id TEXT PRIMARY KEY, source TEXT, title TEXT, cwd TEXT, updated_at INTEGER,
                archived INTEGER, thread_source TEXT, recency_at_ms INTEGER,
                attached_thread_parent_id TEXT, preview TEXT
            );
            INSERT INTO threads VALUES
                ('\(finished)', 'vscode', 'Tidy the changelog', '/tmp', \(seconds), 0, 'user', \(seconds * 1000), NULL, 'Tidy'),
                ('\(stopped)', 'vscode', 'Rename the helpers', '/tmp', \(seconds), 0, 'user', \(seconds * 1000), NULL, 'Rename');
            PRAGMA wal_checkpoint(TRUNCATE);
            """)
        createFixtureDatabase(at: history, sql: """
            PRAGMA journal_mode = WAL;
            CREATE TABLE thread_turns (
                thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER, status TEXT, started_at INTEGER,
                completed_at INTEGER, first_user_item_id TEXT, PRIMARY KEY (thread_id, turn_id)
            );
            INSERT INTO thread_turns VALUES
                ('\(finished)', 'turn', 1, 'completed', \(seconds - 90), \(seconds - 60), 'first'),
                ('\(stopped)', 'turn', 1, 'interrupted', \(seconds - 90), \(seconds - 80), 'first');
            PRAGMA wal_checkpoint(TRUNCATE);
            """)
        for database in [state, history] {
            for suffix in ["-wal", "-shm"] { try? files.removeItem(atPath: database.path + suffix) }
        }

        let statuses = Dictionary(uniqueKeysWithValues: CodexProvider(home: home).scan().map { ($0.id, $0.status) })
        precondition(statuses == ["codex:" + finished: .ready, "codex:" + stopped: .idle],
                     "Chats in a Codex that has closed its databases should keep their status, got \(statuses)")
        precondition(!files.fileExists(atPath: history.path + "-wal") && !files.fileExists(atPath: history.path + "-shm")
                     && !files.fileExists(atPath: state.path + "-wal"),
                     "Reading a closed database must not create files beside it")

        let nextState = home.appendingPathComponent("state_6.sqlite")
        let nextHistory = home.appendingPathComponent("thread_history_2.sqlite")
        try? files.moveItem(at: state, to: nextState)
        try? files.moveItem(at: history, to: nextHistory)
        createFixtureDatabase(at: nextHistory, sql: """
            CREATE TABLE IF NOT EXISTS thread_items (
                thread_id TEXT, turn_id TEXT, item_id TEXT, rollout_ordinal INTEGER,
                item_type TEXT, item_json TEXT
            );
            """)
        let bumped = CodexProvider(home: home).scan()
        precondition(Set(bumped.map(\.id)) == ["codex:" + finished, "codex:" + stopped],
                     "CodexProvider should follow bumped SQLite schema versions")
        if let stoppedSession = bumped.first(where: { $0.id == "codex:" + stopped }) {
            let evidence = SessionEvidenceReader(codexHome: home).read(stoppedSession, includeTranscript: false)
            precondition(evidence.activityContext?.contains("interrupted") == true,
                         "SessionEvidenceReader should resolve bumped thread_history SQLite versions")
        }
    }

    /// First launch turns on "Open at login" only for an installed app, never for a copy macOS will discard.
    private static func checkListScroll() {
        let ids = ["a", "b", "c", "d"]
        // The ends scroll all the way, so the first row brings back its header and the list's top inset.
        precondition(ListScroll.target(in: ids, to: "a", from: "b") == .init(id: ListScroll.top, anchor: .top))
        precondition(ListScroll.target(in: ids, to: "d", from: "c") == .init(id: ListScroll.bottom, anchor: .bottom))
        // A step shows the row beyond, so the selection stays clear of the pinned header and of the edge.
        precondition(ListScroll.target(in: ids, to: "b", from: "c") == .init(id: "a", anchor: nil))
        precondition(ListScroll.target(in: ids, to: "c", from: "b") == .init(id: "d", anchor: nil))
        precondition(ListScroll.target(in: ids, to: "b", from: "d") == .init(id: "a", anchor: nil))
        precondition(ListScroll.target(in: ids, to: "c", from: nil) == .init(id: "c", anchor: nil))
        precondition(ListScroll.target(in: ids, to: "c", from: "gone") == .init(id: "c", anchor: nil))
        precondition(ListScroll.target(in: ids, to: "x", from: "a") == .init(id: "x", anchor: nil))
        precondition(ListScroll.target(in: ["a"], to: "a", from: nil) == .init(id: ListScroll.top, anchor: .top))
        precondition(ListScroll.reveal(in: ids, "a", anchor: .center) == .init(id: ListScroll.top, anchor: .top))
        precondition(ListScroll.reveal(in: ids, "c", anchor: .center) == .init(id: "c", anchor: .center))
    }

    private static func checkOpenAtLogin() {
        precondition(PreferencesModel.canOpenAtLogin(from: "/Applications/Side Eye.app")
                     && PreferencesModel.canOpenAtLogin(from: "/Users/sam/Applications/Side Eye.app"),
                     "An installed app should open at login from its first launch")
        precondition(!PreferencesModel.canOpenAtLogin(
            from: "/private/var/folders/ab/cd/T/AppTranslocation/0A1B2C3D/d/Side Eye.app"),
                     "A download macOS runs from a temporary copy should not register that copy")
        precondition(!PreferencesModel.canOpenAtLogin(from: "/Users/sam/side-eye/.build/debug"),
                     "A development build has no app to open at login")
    }

    /// Removes a check's own settings, and the empty file macOS would otherwise leave in Preferences for
    /// every run.
    private static func discard(_ defaults: UserDefaults, suite: String) {
        defaults.removePersistentDomain(forName: suite)
        CFPreferencesAppSynchronize(suite as CFString)
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Preferences/\(suite).plist")
        try? FileManager.default.removeItem(at: file)
    }

    /// With previews on and no summary model, the sidebar says so until the person hides the note.
    private static func checkSummaryNote(now: Date) {
        let store = SessionStore(defaults: nil)
        store.ingest([sample("note", .codex, "Sample chat", .working, now)])
        let plain = OverlayMetrics.sidebarHeight(for: store)
        store.summaryModelMissing = true
        precondition(!store.showsSummaryNote && OverlayMetrics.sidebarHeight(for: store) == plain,
                     "Without previews there is nothing to explain")
        store.setShowsAllSummaries(true)
        let previews = OverlayMetrics.sidebarHeight(for: store)
        precondition(store.showsSummaryNote, "Previews without the model should say that it is not installed")
        store.summaryModelMissing = false
        precondition(!store.showsSummaryNote
                     && previews - OverlayMetrics.sidebarHeight(for: store) == OverlayMetrics.noteHeight,
                     "The note should take its own height and go once the model is there")
        store.summaryModelMissing = true
        store.setQuery("sample")
        precondition(!store.showsSummaryNote, "Search has no room for the note")
        store.setQuery(nil)
        store.hideSummaryNote()
        precondition(!store.showsSummaryNote, "A hidden note should stay hidden")
    }

    /// A newcomer gets the welcome window at every launch until they have closed it once.
    /// The daily question about a newer release: when it is asked, what it does with the answer, and
    /// what the sidebar and the Update button make of it. Nothing here reaches the network.
    private static func checkUpdates(now: Date) {
        func version(_ text: String) -> AppVersion { AppVersion(text)! }
        precondition(version("0.18.10") > version("0.18.9") && version("0.19.0") > version("0.18.10")
                     && version("v1.0.0") > version("0.99.99") && version("v0.18.6") == version("0.18.6"),
                     "Versions compare number by number, not letter by letter")
        precondition(version("v0.18.6").description == "0.18.6")
        for text in ["", "0.18", "0.18.6.1", "0.18.x", "0.18.-6", "1..2", "latest", "0.18.6-beta", "٠.١.٢"] {
            precondition(AppVersion(text) == nil, "\(text) is not a version")
        }
        func page(_ text: String) -> AppVersion? { UpdateCheck.version(fromReleasePage: URL(string: text)) }
        precondition(page("https://github.com/Jan-ebb/side-eye/releases/tag/v0.19.0") == version("0.19.0"))
        precondition(page("https://github.com/Jan-ebb/side-eye/releases") == nil
                     && page("https://github.com/Jan-ebb/side-eye/releases/latest") == nil
                     && page("https://example.com/Jan-ebb/side-eye/releases/tag/v0.19.0") == nil
                     && page("http://github.com/Jan-ebb/side-eye/releases/tag/v0.19.0") == nil
                     && UpdateCheck.version(fromReleasePage: nil) == nil,
                     "Only a release page on GitHub names a version")
        precondition(UpdateCheck.newestRelease.scheme == "https" && UpdateCheck.newestRelease.host == "github.com")
        let day = UpdateCheck.interval
        precondition(!UpdateCheck.isDue(last: now.addingTimeInterval(-day + 60), now: now)
                     && UpdateCheck.isDue(last: now.addingTimeInterval(-day), now: now)
                     && UpdateCheck.isDue(last: now.addingTimeInterval(3600), now: now),
                     "Once a day, and a clock set back does not stop the checks")

        let writable: (String) -> Bool = { $0 == "/Applications" }
        precondition(UpdateInstaller.installFolder(forBundleAt: "/Applications/Side Eye.app", isWritable: writable) == "/Applications"
                     && UpdateInstaller.installFolder(forBundleAt: "/Applications/Side Eye.app", isWritable: { _ in false }) == "/Applications"
                     && UpdateInstaller.installFolder(forBundleAt: "/Volumes/Read Only/Side Eye.app", isWritable: writable) == nil
                     && UpdateInstaller.installFolder(forBundleAt: "/private/var/folders/x/AppTranslocation/y/d/Side Eye.app",
                                                      isWritable: { _ in true }) == nil
                     && UpdateInstaller.installFolder(forBundleAt: "/tmp/.build/debug/SideEye", isWritable: { _ in true }) == nil,
                     "The update goes where this copy is, and never duplicates a /Applications copy elsewhere")
        let environment = UpdateInstaller.environment(version: version("0.19.0"), bundlePath: "/Applications/Side Eye.app",
                                                      home: "/Users/sample", isWritable: writable)
        precondition(environment == ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/Users/sample",
                                     "SIDE_EYE_VERSION": "0.19.0", "SIDE_EYE_INSTALL_DIR": "/Applications"],
                     "The installer is told the version and the folder, and nothing else")

        let suite = "side-eye.self-test.updates.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { discard(defaults, suite: suite) }
        let store = SessionStore(defaults: defaults)
        store.ingest([sample("update", .codex, "Sample chat", .working, now)])
        let plain = OverlayMetrics.sidebarHeight(for: store)
        let settings = PreferencesModel(store: store, defaults: defaults)
        settings.currentVersion = version("0.18.6")
        final class Answers: @unchecked Sendable {
            var newest: AppVersion?
            var asked = 0
        }
        let answers = Answers()
        settings.newestRelease = { answers.asked += 1; return answers.newest }
        var installs: [AppVersion] = []
        var installerStarts = true
        var installerFailed: (@Sendable () -> Void)?
        settings.startInstaller = { version, failed in
            installs.append(version)
            installerFailed = failed
            return installerStarts
        }
        /// Lets work that hops to the main actor through while this check waits.
        func settle(_ done: () -> Bool = { false }) {
            let deadline = Date().addingTimeInterval(done() ? 0 : 0.3)
            while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        func check(at time: Date) {
            var finished = false
            Task { @MainActor in
                await settings.checkForUpdateIfDue(now: time)
                finished = true
            }
            settle { finished }
            precondition(finished, "The check for a newer release never ended")
        }

        precondition(settings.updateChecksEnabled && settings.update == nil, "Checks are on unless switched off")
        answers.newest = version("0.19.0")
        check(at: now)
        precondition(answers.asked == 0, "Nothing is asked before Side Eye has run once")
        // Its first run starts the day's wait.
        defaults.set(now, forKey: "updateLastCheck")
        check(at: now.addingTimeInterval(day - 60))
        precondition(answers.asked == 0 && settings.update == nil, "The first question waits a day")
        check(at: now.addingTimeInterval(day))
        precondition(answers.asked == 1 && settings.update == UpdateOffer(version: version("0.19.0")), "A newer release is offered")
        precondition(store.note == .update(UpdateOffer(version: version("0.19.0")))
                     && OverlayMetrics.sidebarHeight(for: store) - plain == OverlayMetrics.noteHeight,
                     "The sidebar offers the update in a note of its own height")
        check(at: now.addingTimeInterval(day + 3600))
        precondition(answers.asked == 1, "One answer lasts a day")

        // Without an answer, as when offline, the offer stays and the next look asks again.
        answers.newest = nil
        check(at: now.addingTimeInterval(2 * day))
        check(at: now.addingTimeInterval(2 * day + 3600))
        precondition(answers.asked == 3 && settings.update?.version == version("0.19.0"))

        // The update note comes before the model note, and only one shows.
        store.setShowsAllSummaries(true)
        store.summaryModelMissing = true
        precondition(store.note == .update(UpdateOffer(version: version("0.19.0"))) && !store.showsSummaryNote)
        store.hideUpdateNote()
        precondition(store.note == .summaryModel && settings.update != nil, "Hiding the note keeps the offer in Settings")
        store.summaryModelMissing = false
        precondition(store.note == nil)
        answers.newest = version("0.19.1")
        check(at: now.addingTimeInterval(3 * day))
        precondition(store.note == .update(UpdateOffer(version: version("0.19.1"))), "A later release is offered again")
        precondition(SessionStore(defaults: defaults).hiddenUpdate == "0.19.0", "The hidden version is remembered")

        // Pressing Update runs the installer for the offered version. One that cannot start, or stops
        // with an error, says so and can be tried again.
        installerStarts = false
        settings.installUpdate()
        precondition(installs == [version("0.19.1")] && settings.update?.phase == .failed
                     && settings.update?.actionTitle == "Try Again")
        installerStarts = true
        settings.installUpdate()
        precondition(installs.count == 2 && settings.update?.phase == .installing && settings.update?.actionTitle == nil)
        settings.installUpdate()
        precondition(installs.count == 2, "An update on its way is not started twice")
        store.hideUpdateNote()
        precondition(store.note == .update(UpdateOffer(version: version("0.19.1"), phase: .installing)),
                     "An update on its way stays in view")
        installerFailed?()
        settle { settings.update?.phase == .failed }
        precondition(settings.update?.phase == .failed && store.update?.phase == .failed)

        // A copy that is already the newest, or newer than the newest release, is offered nothing.
        let later = PreferencesModel(store: SessionStore(defaults: nil), defaults: defaults)
        later.currentVersion = version("0.19.1")
        later.newestRelease = { nil }
        later.startUpdateChecks(now: now.addingTimeInterval(3 * day))
        precondition(later.update == nil, "The release this copy already is should not be offered")
        let earlier = PreferencesModel(store: SessionStore(defaults: nil), defaults: defaults)
        earlier.currentVersion = version("0.18.6")
        earlier.newestRelease = { nil }
        earlier.startUpdateChecks(now: now.addingTimeInterval(3 * day))
        precondition(earlier.update?.version == version("0.19.1"), "A found release is offered again at the next launch")

        // Switched off: the offer goes and nothing more is asked.
        let asked = answers.asked
        settings.updateChecksEnabled = false
        check(at: now.addingTimeInterval(9 * day))
        precondition(settings.update == nil && store.update == nil && answers.asked == asked
                     && defaults.object(forKey: "updateChecks") as? Bool == false)
        // Switched back on, it asks at once.
        answers.newest = version("0.20.0")
        settings.updateChecksEnabled = true
        settle { settings.update != nil }
        precondition(answers.asked == asked + 1 && settings.update?.version == version("0.20.0"))

        // Check for Updates asks at once, whatever the daily clock says, and says what it found.
        func checkNow(_ model: PreferencesModel) -> UpdateCheckResult {
            var result: UpdateCheckResult?
            Task { @MainActor in result = await model.checkForUpdatesNow(now: now.addingTimeInterval(9 * day)) }
            settle { result != nil }
            guard let result else { preconditionFailure("Check for Updates never answered") }
            return result
        }
        let before = answers.asked
        answers.newest = version("0.21.0")
        precondition(checkNow(settings) == .available(version("0.21.0")) && answers.asked == before + 1
                     && settings.update == UpdateOffer(version: version("0.21.0")),
                     "Check for Updates should find a newer release without waiting a day")
        store.hideUpdateNote()
        precondition(store.note == nil)
        settings.updateChecksEnabled = false
        precondition(settings.update == nil)
        precondition(checkNow(settings) == .available(version("0.21.0")) && store.note == .update(UpdateOffer(version: version("0.21.0"))),
                     "Asked for by hand, the offer shows with the daily check off and its note put away")
        answers.newest = version("0.18.6")
        precondition(checkNow(settings) == .newest(version("0.18.6")) && settings.update == nil && store.note == nil,
                     "With nothing newer, the offer goes and the answer names this version")
        answers.newest = nil
        precondition(checkNow(settings) == .unreachable)
        precondition(UpdateCheckResult.available(version("0.21.0")).message == "Side Eye 0.21.0 is available"
                     && UpdateCheckResult.newest(version("0.21.0")).message == "Side Eye 0.21.0 is the newest version")
        settings.updateChecksEnabled = true
        settle()

        // A development build has no version, so it asks nothing.
        let bare = PreferencesModel(store: SessionStore(defaults: nil), defaults: defaults)
        bare.currentVersion = nil
        bare.newestRelease = { preconditionFailure("A build without a version must not ask") }
        bare.startUpdateChecks(now: now.addingTimeInterval(30 * day))
        settle()
        precondition(bare.update == nil)
        var bareResult: UpdateCheckResult?
        Task { @MainActor in bareResult = await bare.checkForUpdatesNow() }
        settle { bareResult != nil }
        precondition(bareResult == .unversioned, "A build without a version says so and asks nothing")
    }

    /// ⇧↑ and ⇧↓ mark a run of chats, a Shift-click does the same with the mouse, and Archive and Later
    /// then take all of them in one step that one Undo reverses.
    private static func checkMarks(now: Date) {
        let store = SessionStore(defaults: nil)
        store.ingest((1...5).map {
            sample("mark\($0)", .codex, "Marked chat \($0)", .working, now.addingTimeInterval(-Double($0) * 60))
        })
        let ids = store.navigableIDs
        precondition(ids.count == 5 && store.canMark && !store.hasMarks)

        store.selectedID = ids[1]
        store.extendMarks(by: 1)
        precondition(store.markedIDs == Array(ids[1...2]) && store.selectedID == ids[2], "⇧↓ marks the row it leaves and the one it reaches")
        store.extendMarks(by: 1)
        precondition(store.markedIDs == Array(ids[1...3]))
        store.extendMarks(by: -1)
        precondition(store.markedIDs == Array(ids[1...2]), "⇧↑ takes the last mark back")
        store.extendMarks(by: -1)
        precondition(!store.hasMarks && store.markedIDs.isEmpty && store.selectedID == ids[1], "Back where the run began, nothing is marked")
        store.extendMarks(by: -1)
        precondition(store.markedIDs == Array(ids[0...1]) && store.selectedID == ids[0], "The run goes upwards from the same start")
        store.extendMarks(by: -1)
        precondition(store.markedIDs == Array(ids[0...1]), "The top row ends the run")

        store.selectedID = ids[3]
        precondition(!store.hasMarks, "Moving the selection any other way drops the marks")
        precondition(store.allowsHoverSelection(shiftHeld: false) && !store.allowsHoverSelection(shiftHeld: true),
                     "Holding Shift should freeze hover selection until the click marks the range")
        store.extendMarks(to: ids[1])
        precondition(store.markedIDs == Array(ids[1...3]) && store.selectedID == ids[1], "A Shift-click marks from the selected row to the clicked one")
        store.extendMarks(to: ids[4])
        precondition(store.markedIDs == Array(ids[3...4]), "A second Shift-click keeps where the run began")

        // Archive takes every marked chat, and one Undo brings them all back.
        store.selectedID = ids[1]
        store.extendMarks(by: 1)
        store.extendMarks(by: 1)
        let marked = store.markedSessions
        precondition(marked.map(\.id) == Array(ids[1...3]))
        store.hide(marked)
        precondition(store.navigableIDs == [ids[0], ids[4]] && !store.hasMarks && store.selectedID == ids[4],
                     "Archiving the marked chats leaves the rest, with the selection where they were")
        precondition(store.undoHide() && store.navigableIDs == ids, "One Undo brings all of them back")

        // Later takes them the same way, and in Later the same key sends them back.
        store.selectedID = ids[0]
        store.extendMarks(by: 1)
        precondition(store.toggleLater(store.markedSessions) == true && store.navigableIDs == Array(ids[2...]))
        store.setFilter(.later)
        precondition(Set(store.navigableIDs) == Set(ids[0...1]) && store.canMark)
        store.selectedID = store.navigableIDs.first
        store.extendMarks(by: 1)
        precondition(store.hasMarks && store.toggleLater(store.markedSessions) == false && store.navigableIDs.isEmpty)
        precondition(store.undoHide() && Set(store.navigableIDs) == Set(ids[0...1]), "One Undo puts both back in Later")
        precondition(store.toggleLater(store.shownRows.map(\.session)) == false)

        // Marks belong to triage: none in Favorites, in search, in the number picker or under the palette.
        store.setFilter(.favorites)
        precondition(!store.canMark)
        store.setFilter(.all)
        store.selectedID = ids[2]
        store.extendMarks(by: 1)
        precondition(store.hasMarks)
        store.setQuery("marked")
        precondition(!store.hasMarks && !store.canMark)
        store.setQuery(nil)
        store.selectedID = ids[2]
        store.extendMarks(by: 1)
        store.numberEntry = ""
        precondition(!store.hasMarks && !store.canMark)
        store.numberEntry = nil
        store.selectedID = ids[2]
        store.extendMarks(by: 1)
        store.openPalette()
        precondition(!store.hasMarks && !store.canMark)
        store.closePalette()
        store.selectedID = ids[2]
        store.extendMarks(by: 1)
        store.setFilter(.later)
        precondition(!store.hasMarks, "Another list starts without marks")
    }

    /// The pointer's place decides which row it is on, from where the rows say they are. Only the pointer
    /// moving, or a scroll, changes that.
    private static func checkPointerTracker(now: Date) {
        let tracker = PointerTracker()
        let list = UUID(), palette = UUID()
        func row(_ top: CGFloat) -> CGRect { CGRect(x: 0, y: top, width: 400, height: 30) }
        tracker.setViewport(CGRect(x: 0, y: 40, width: 400, height: 200), owner: list)
        tracker.setFrame(row(40), for: .row("one"), owner: list, now: now)
        tracker.setFrame(row(70), for: .row("two"), owner: list, now: now)
        precondition(tracker.region == nil, "Rows saying where they are point at nothing")
        tracker.move(to: CGPoint(x: 50, y: 50))
        precondition(tracker.region == .row("one"))
        tracker.move(to: CGPoint(x: 50, y: 80))
        precondition(tracker.region == .row("two"))

        tracker.setFrame(row(70), for: .row("one"), owner: list, now: now)
        tracker.setFrame(row(100), for: .row("two"), owner: list, now: now)
        precondition(tracker.region == .row("two"), "A list that shifts under a resting pointer selects nothing")
        tracker.scrolled(at: now)
        tracker.setFrame(row(70), for: .row("one"), owner: list, now: now.addingTimeInterval(0.1))
        precondition(tracker.region == .row("one"), "After a scroll the row now under the pointer counts")
        tracker.setFrame(row(100), for: .row("two"), owner: list, now: now.addingTimeInterval(5))
        precondition(tracker.region == .row("one"))

        tracker.setFrame(row(230), for: .row("three"), owner: list, now: now)
        tracker.move(to: CGPoint(x: 50, y: 245))
        precondition(tracker.region == nil, "A row scrolled out under the bar cannot be pointed at")
        tracker.setFrame(CGRect(x: 0, y: 70, width: 400, height: 24), for: .cover("header"), owner: list, now: now)
        tracker.move(to: CGPoint(x: 50, y: 80))
        precondition(tracker.region == nil, "A pinned header covers the row beneath it")
        tracker.move(to: CGPoint(x: 50, y: 97))
        precondition(tracker.region == .row("one"))

        var showsPalette = false
        tracker.showsPalette = { showsPalette }
        tracker.setFrame(row(70), for: .paletteEntry(2), owner: palette, now: now)
        tracker.move(to: CGPoint(x: 50, y: 96))
        precondition(tracker.region == .row("one"), "Without the palette its entries are not there to point at")
        showsPalette = true
        tracker.move(to: CGPoint(x: 50, y: 80))
        precondition(tracker.region == .paletteEntry(2), "With the palette open, only its entries are")
        tracker.setFrame(nil, for: .paletteEntry(2), owner: list, now: now)
        tracker.move(to: CGPoint(x: 50, y: 81))
        precondition(tracker.region == .paletteEntry(2), "Only the view that reported a place can take it away")
        tracker.setFrame(nil, for: .paletteEntry(2), owner: palette, now: now)
        tracker.move(to: CGPoint(x: 50, y: 80))
        precondition(tracker.region == nil)
        showsPalette = false
        tracker.move(to: CGPoint(x: 50, y: 97))
        precondition(tracker.region == .row("one"))
        tracker.move(to: nil)
        precondition(tracker.region == nil, "A pointer that has left is on nothing")
    }

    /// The three dots lead to Settings, the welcome window and Quit.
    private static func checkMoreMenu() {
        var chosen: [String] = []
        let menu = OverlayController.moreMenu(settings: { chosen.append("settings") },
                                              checkForUpdates: { chosen.append("updates") },
                                              welcome: { chosen.append("welcome") }, quit: { chosen.append("quit") })
        precondition(menu.items.map(\.title) == ["Settings", "Check for Updates", "Welcome to Side Eye", "", "Quit Side Eye"]
                     && menu.items[3].isSeparatorItem, "Quit has to be reachable from the sidebar")
        for item in menu.items where !item.isSeparatorItem {
            precondition(item.isEnabled && item.action != nil)
            NSApp.sendAction(item.action!, to: item.target, from: item)
        }
        precondition(chosen == ["settings", "updates", "welcome", "quit"])

        let bar = AppDelegate.mainMenu(target: nil, settings: #selector(NSWindow.orderFront(_:)),
                                       quit: #selector(NSApplication.terminate(_:)))
        let keys = bar.items.compactMap(\.submenu).flatMap(\.items)
            .filter { !$0.isSeparatorItem }.map(\.keyEquivalent)
        precondition(keys == [",", "q", "z", "z", "x", "c", "v", "a", "w", "m", "f"],
                     "The hidden main menu should carry the standard app, edit, window and full screen shortcuts")
        let withBoard = AppDelegate.mainMenu(target: nil, settings: #selector(NSWindow.orderFront(_:)),
                                             quit: #selector(NSApplication.terminate(_:)),
                                             board: #selector(NSWindow.orderFront(_:)))
        precondition(withBoard.items.first?.submenu?.items.first?.title == "Open Board")
    }

    /// The Usage tab reads each app's own record of its quota from invented files laid out as the apps
    /// write them, and says so plainly for an app that keeps none.
    private static func checkUsage(now: Date) {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-usage-" + UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: home) }
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func line(_ minutesAgo: Double, _ limits: String, type: String = "token_count") -> String {
            #"{"timestamp":"\#(stamp.string(from: now.addingTimeInterval(-minutesAgo * 60)))","type":"event_msg","payload":{"type":"\#(type)","info":null,"rate_limits":\#(limits)}}"#
        }
        let fiveHour = now.addingTimeInterval(2 * 3_600).timeIntervalSince1970
        let week = now.addingTimeInterval(3 * 86_400).timeIntervalSince1970
        let older = #"{"limit_id":"codex","limit_name":null,"primary":{"used_percent":10.0,"window_minutes":300,"resets_at":\#(fiveHour)},"secondary":{"used_percent":30.0,"window_minutes":10080,"resets_at":\#(week)},"credits":null,"plan_type":"plus"}"#
        let newer = #"{"limit_id":"codex","limit_name":null,"primary":{"used_percent":22.5,"window_minutes":300,"resets_at":\#(fiveHour)},"secondary":{"used_percent":41.0,"window_minutes":10080,"resets_at":\#(week)},"credits":{"has_credits":true,"unlimited":false,"balance":"1250.75"},"individual_limit":null,"spend_control_reached":null,"plan_type":"pro","rate_limit_reached_type":null}"#
        let model = #"{"limit_id":"codex_lark","limit_name":"Lark","primary":{"used_percent":5.0,"window_minutes":10080,"resets_at":\#(week)},"secondary":null,"credits":null,"plan_type":"pro"}"#
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: now)
        let today = home.appending(path: String(format: ".codex/sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try! files.createDirectory(at: today, withIntermediateDirectories: true)
        // A chat that quotes the field name is not a snapshot, and the newest snapshot of each limit wins.
        let log = [line(50, older), line(30, model), line(20, newer),
                   #"{"timestamp":"\#(stamp.string(from: now))","type":"response_item","payload":{"type":"message","text":"what does \"rate_limits\" mean"}}"#]
        try! log.joined(separator: "\n").write(to: today.appending(path: "rollout-fixture-a.jsonl"), atomically: true, encoding: .utf8)
        try! line(40, older).write(to: today.appending(path: "rollout-fixture-b.jsonl"), atomically: true, encoding: .utf8)

        let codex = UsageStore.codex(home: home, now: now)
        precondition(codex.plan == "Pro" && codex.credits == "1,250 credits left"
                     && codex.readAt.map { abs($0.timeIntervalSince(now.addingTimeInterval(-1_200))) < 1 } == true,
                     "Codex usage should come from its newest snapshot")
        precondition(codex.meters.map(\.label) == ["5-hour", "Weekly", "Lark weekly"]
                     && codex.meters.map(\.usedPercent) == [22.5, 41, 5]
                     && codex.meters[0].resetsAt.map { abs($0.timeIntervalSince1970 - fiveHour) < 1 } == true,
                     "Codex should show both windows and the limit one model has of its own")

        // Grok Bot names each persisted slice by the Base32 of its key, with the account percent-encoded.
        let grok = home.appending(path: "Library/Application Support/Grok Bot/sand-client-persistence")
        try! files.createDirectory(at: grok, withIntermediateDirectories: true)
        let account = "fixture@example.com/1"
        try! #"{"schemaVersion":1,"value":"\#(account)"}"#.write(
            to: grok.appending(path: DesktopProvider.grokBlobName("sand.client.slice.client-meta.account-slot")),
            atomically: true, encoding: .utf8)
        let encoded = account.addingPercentEncoding(withAllowedCharacters: DesktopProvider.componentCharacters)!
        let resetMs = Int(now.addingTimeInterval(5 * 86_400).timeIntervalSince1970 * 1000)
        let readMs = Int(now.addingTimeInterval(-120).timeIntervalSince1970 * 1000)
        try! #"{"schemaVersion":3,"value":{"kind":"present","reading":{"usage":{"percentUsed":37.4,"nextResetMs":\#(resetMs),"isSandTrial":false,"onDemand":null,"grokPlanLabel":"Fixture Plan"},"readAtMs":\#(readMs)},"expiresAtMs":\#(resetMs)}}"#.write(
            to: grok.appending(path: DesktopProvider.grokBlobName("sand.client.slice.account.\(encoded).weekly-usage.cache")),
            atomically: true, encoding: .utf8)
        let grokReport = UsageStore.grok(home: home)
        precondition(grokReport.plan == "Fixture Plan" && grokReport.meters.map(\.label) == ["Weekly"]
                     && grokReport.meters.first?.usedPercent == 37.4 && grokReport.credits == nil,
                     "Grok Bot usage should come from its weekly cache")

        let cursor = home.appending(path: "Library/Application Support/Cursor/User/globalStorage")
        try! files.createDirectory(at: cursor, withIntermediateDirectories: true)
        createFixtureDatabase(at: cursor.appending(path: "state.vscdb"), sql: """
            CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);
            INSERT INTO ItemTable VALUES ('cursorAuth/stripeMembershipType', 'pro_plus');
            """)
        try! files.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)

        // Every app found and switched on gets a section; Antigravity has no folder here, so none.
        let suite = "side-eye.usage-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { discard(defaults, suite: suite) }
        var reports = UsageStore.reports(home: home, defaults: defaults, now: now)
        precondition(reports.map(\.source) == [.codex, .claude, .cursor, .grok])
        precondition(reports[1] == UsageReport(source: .claude, canFetch: true) && reports[2].plan == "Pro Plus" && !reports[2].hasReading,
                     "An app that keeps no usage on this Mac should say so, not guess")
        precondition(UsageFetch.sources.allSatisfy { !UsageFetch.isOn($0, in: defaults) } && !UsageFetch.isOn(.codex, in: defaults),
                     "Every usage fetch is off until switched on")
        let center = UsageCenter()
        center.defaults = defaults
        center.home = home
        precondition(center.reports(now: now) == reports.map { local in
            var offer = local
            offer.offersFetch = local.canFetch
            return offer
        }, "With every fetch off, Usage shows only what is on disk, and offers each fetch")
        let settings = PreferencesModel(store: SessionStore(defaults: nil), defaults: defaults)
        precondition(UsageFetch.sources.allSatisfy { settings.usageFetch[$0] == false }, "Settings shows each fetch off at first")
        defaults.set(false, forKey: Source.claude.enabledKey)
        reports = UsageStore.reports(home: home, defaults: defaults, now: now)
        precondition(reports.map(\.source) == [.codex, .cursor, .grok], "A switched-off app should stay out of Usage")

        let titles = UsageStore.lines(reports, now: now).map { $0.trimmingCharacters(in: .whitespaces) }
        precondition(titles.first == "Codex"
                     && titles.contains("1,250 credits left")
                     && titles.contains("Pro Plus plan, usage not stored on this Mac")
                     && titles.contains("Fixture Plan, as of " + UsageStore.timeText(now.addingTimeInterval(-120), now: now, saysAt: false))
                     && titles.contains { $0.hasPrefix("5-hour: 23% used, resets at ") }
                     && titles.contains { $0.hasPrefix("Weekly: 37% used, resets ") },
                     "Usage should list each app's windows, credits and plan: \(titles)")
        precondition(!titles.contains { $0.hasSuffix("…") || $0.contains("·") }, "No dots in Usage")
        precondition(UsageStore.meterText(UsageMeter(label: "Weekly", usedPercent: 80, resetsAt: now.addingTimeInterval(-60)), now: now)
                     .hasSuffix("no reading since"), "A window that has reset since the reading should not show the old share")
        precondition(UsageStore.percentText(0.4) == "under 1%" && UsageStore.windowName(minutes: 1_440) == "1-day")
        precondition(UsageStore.lines([], now: now) == ["No agent apps found"])

        // Usage is the last tab, after the chat lists, and lists no chats of its own.
        precondition(SessionFilter.tabs.last == .usage && SessionFilter.usage.label == "Usage")
        // The tab: what each block holds, and that its height is the sum of its parts.
        let offered = UsageReport(source: .cursor, plan: "Pro plan", canFetch: true, offersFetch: true)
        precondition(UsageLayout.items(offered, fetching: false) == [.offer]
                     && UsageLayout.items(UsageReport(source: .claude, canFetch: true), fetching: false) == [.nothing]
                     && UsageLayout.items(UsageReport(source: .claude, note: "Asking Anthropic", canFetch: true), fetching: true)
                         == [.note("Asking Anthropic", failed: false)],
                     "An app with its fetch off offers it; one being asked says so without an error")
        let codexItems = UsageLayout.items(reports[0], fetching: false)
        precondition(codexItems.count == reports[0].meters.count + 1
                     && UsageLayout.blockHeight(reports[0], fetching: false)
                         == UsageLayout.header + 2 * UsageLayout.bodyPadding
                            + CGFloat(reports[0].meters.count) * UsageLayout.meter + UsageLayout.line)
        precondition(UsageLayout.plan(UsageReport(source: .grok, plan: "Grok Bot Plan")) == nil
                     && UsageLayout.plan(UsageReport(source: .grok, plan: "Grok Bot Heavy")) == "Heavy"
                     && UsageLayout.plan(UsageReport(source: .claude, plan: "Max plan")) == "Max plan",
                     "The band should not repeat the app's name in its plan")
        precondition(UsageLayout.left(98.3) == "2% left" && UsageLayout.left(100) == "0% left"
                     && UsageCenter.openInterval(.antigravity) < UsageCenter.openInterval(.claude))
        precondition(UsageLayout.percent(0.4) == "<1%" && UsageLayout.percent(55.6) == "56%" && UsageLayout.percent(0) == "0%")
        precondition(UsageLayout.age(now.addingTimeInterval(-30), now: now) == "now"
                     && UsageLayout.age(now.addingTimeInterval(-300), now: now) == "5m"
                     && UsageLayout.age(now.addingTimeInterval(-7_200), now: now) == "2h")
        // The fixture windows show invented readings and never read or ask.
        let fixtureCenter = UsageCenter()
        fixtureCenter.defaults = defaults
        fixtureCenter.home = home
        fixtureCenter.fixture = [offered]
        fixtureCenter.open()
        fixtureCenter.refreshNow()
        precondition(fixtureCenter.shown == [offered] && fixtureCenter.running.isEmpty)
        precondition(!fixtureCenter.canRetry(.claude, now: now) && !center.canRetry(.cursor, now: now),
                     "Try again asks nothing in the fixture windows or for a fetch that is switched off")
        precondition(UsageLayout.listHeight(fixtureCenter)
                     == UsageLayout.blockHeight(offered, fetching: false) + OverlayMetrics.listInset)
        checkUsageFetch(now: now, home: home)
        print("Usage checks passed (Codex windows, model limits and credits, Grok Bot weekly cache, Cursor plan, apps without usage, fetched answers).")
    }

    /// Claude Code's Keychain item as `security find-generic-password -w` prints it, invented: the line
    /// break goes, the token and plan are read, and the tool's exit codes become plain errors.
    private static func checkClaudeSignIn(now: Date) {
        let printed = Data("{\"claudeAiOauth\":{\"accessToken\":\"invented-lark-token\",\"expiresAt\":1900000000000,\"subscriptionType\":\"max\"}}\n".utf8)
        let data = try! UsageFetch.securityToolResult(status: 0, output: printed, app: "Claude Code")
        precondition(data.last == UInt8(ascii: "}"), "the line break security prints is dropped")
        let credentials = try! UsageFetch.claudeCredentials(from: data)
        precondition(credentials.token == "invented-lark-token" && credentials.plan == UsageStore.planName("max")
                     && credentials.expiresAt == Date(timeIntervalSince1970: 1_900_000_000))
        func failure(_ status: Int32, _ output: String) -> String? {
            do { _ = try UsageFetch.securityToolResult(status: status, output: Data(output.utf8), app: "Claude Code") }
            catch let failure as UsageFetch.Failure { return failure.text } catch { return nil }
            return nil
        }
        precondition(failure(44, "") == "Claude Code is not signed in on this Mac")
        precondition(failure(0, "\n") == "Claude Code’s Keychain item is empty")
        precondition(failure(51, "") == "Keychain access to Claude Code’s sign-in was not allowed")
        precondition(failure(36, "")?.hasPrefix("The Keychain could not give") == true)
        let empty = Data("{\"claudeAiOauth\":{\"accessToken\":\"\",\"subscriptionType\":\"pro\"}}".utf8)
        do { _ = try UsageFetch.claudeCredentials(from: empty); preconditionFailure("an empty token is no sign-in") }
        catch let failure as UsageFetch.Failure {
            precondition(failure.text == "Claude Code keeps no sign-in of its own on this Mac to ask with")
        } catch { preconditionFailure("unexpected \(error)") }
    }

    /// The answers of Anthropic, Cursor and Antigravity, invented in the shapes their apps read, become the
    /// same kind of report. Nothing here reads the Keychain or sends a request.
    private static func checkUsageFetch(now: Date, home: URL) {
        checkClaudeSignIn(now: now)
        let stamp = ISO8601DateFormatter()
        let soon = stamp.string(from: now.addingTimeInterval(3_600))
        let later = stamp.string(from: now.addingTimeInterval(4 * 86_400))
        let claude = try! UsageFetch.claudeReport(Data("""
            {"five_hour":{"utilization":31.0,"resets_at":"\(soon)"},"seven_day":{"utilization":12,"resets_at":"\(later)"},
             "seven_day_opus":null,"seven_day_sonnet":{"utilization":4.0,"resets_at":"\(later)"},
             "extra_usage":{"is_enabled":true,"monthly_limit":5000,"used_credits":1250,"utilization":25.0},
             "limits":[{"kind":"weekly","group":"seven_day","percent":9,"resets_at":"\(later)","severity":"normal","is_active":true,
                        "scope":{"model":{"display_name":"Lark"}}}]}
            """.utf8), now: now)
        precondition(claude.meters.map(\.label) == ["5-hour", "Weekly", "Sonnet weekly", "Lark weekly"]
                     && claude.meters.map(\.usedPercent) == [31, 12, 4, 9]
                     && claude.meters[0].resetsAt.map { abs($0.timeIntervalSince(now) - 3_600) < 1 } == true
                     && claude.details == ["Extra usage: 25% of the monthly limit"] && claude.readAt == now && !claude.limitReached,
                     "Anthropic's answer should give the 5-hour, weekly and per-model windows: \(claude.meters)")

        let end = Int(now.addingTimeInterval(12 * 86_400).timeIntervalSince1970 * 1000)
        let cursor = try! UsageFetch.cursorReport(Data("""
            {"billingCycleStart":"1790000000000","billingCycleEnd":"\(end)",
             "planUsage":{"totalSpend":1234,"includedSpend":1234,"remaining":766,"limit":2000,"autoPercentUsed":40.5,"apiPercentUsed":12,"totalPercentUsed":61.7},
             "spendLimitUsage":{"totalSpend":0,"individualLimit":5000,"individualUsed":250,"individualRemaining":4750,"limitType":"user"},
             "enabled":true,"displayMessage":"An invented note"}
            """.utf8))
        precondition(cursor.meters.map(\.label) == ["Included usage", "Auto", "Other models"]
                     && cursor.meters.map(\.usedPercent) == [61.7, 40.5, 12]
                     && cursor.meters[0].resetsAt.map { abs($0.timeIntervalSince1970 * 1000 - Double(end)) < 1 } == true
                     && cursor.credits == nil
                     && cursor.details == ["\(UsageFetch.dollars(1234)) of \(UsageFetch.dollars(2000)) included spent", "An invented note",
                                           "On-demand: \(UsageFetch.dollars(250)) of \(UsageFetch.dollars(5000))"],
                     "Cursor's answer should give the billing period, its two pools, its note and on-demand spending")
        let bonus = try! UsageFetch.cursorReport(Data("""
            {"billingCycleEnd":"\(end)","planUsage":{"totalSpend":5150,"includedSpend":2000,"bonusSpend":3150,"limit":2000,"totalPercentUsed":12.5},
             "displayMessage":"An invented limit note"}
            """.utf8))
        precondition(bonus.details == ["\(UsageFetch.dollars(5150)) spent: \(UsageFetch.dollars(2000)) included, \(UsageFetch.dollars(3150)) free bonus",
                                       "An invented limit note"] && bonus.meters.map(\.usedPercent) == [12.5],
                     "Cursor's free bonus should show beside the included spend: \(bonus.details)")
        let grantEnd = now.addingTimeInterval(40 * 86_400)
        let credits = UsageFetch.cursorCredits(Data("""
            {"activeGrants":[{"grantId":"1","grantType":"promo","remainingCents":"30000","totalCents":"50000","expiresAtMs":"\(Int(grantEnd.timeIntervalSince1970 * 1000))"},
                             {"grantId":"2","totalCents":"25000"}],
             "usageLimitPolicyStatus":{"limitType":"user"}}
            """.utf8), now: now)
        precondition(credits == "\(UsageFetch.dollars(30000)) of \(UsageFetch.dollars(75000)) credits left, expire \(UsageStore.timeText(grantEnd, now: now))"
                     && UsageFetch.cursorCredits(Data(#"{"activeGrants":[]}"#.utf8), now: now) == nil
                     && UsageFetch.cursorCredits(Data(#"{"usageLimitPolicyStatus":{}}"#.utf8), now: now) == nil,
                     "Cursor's credit grants should add up, a spent grant counting as nothing left: \(String(describing: credits))")

        let status = Data("""
            {"userStatus":{"name":"Invented Person","planStatus":{"planInfo":{"planName":"Fixture Pro","monthlyPromptCredits":500},"availablePromptCredits":420},
             "cascadeModelConfigData":{"clientModelConfigs":[
                {"label":"Lark One (High)","quotaInfo":{"remainingFraction":0.75,"resetTime":"\(soon)"}},
                {"label":"Lark One (Low)","quotaInfo":{"remainingFraction":0.75,"resetTime":"\(soon)"}},
                {"label":"Lark Two (High)","quotaInfo":{"remainingFraction":0.75,"resetTime":"\(soon)"}},
                {"label":"Wren (Medium)","quotaInfo":{"resetTime":"\(later)"}},
                {"label":"Model C"}]},
             "userTier":{"id":"tier-x","name":"Fixture Tier","availableCredits":[{"creditType":"GOOGLE_ONE_AI","creditAmount":"1250","minimumCreditAmountForUsage":"50"}]}}}
            """.utf8)
        let summary = Data("""
            {"response":{"groups":[
                {"displayName":"Lark Models","buckets":[
                    {"bucketId":"lark-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.6,"resetTime":"\(later)"},
                    {"bucketId":"lark-5h","displayName":"Five Hour Limit Remaining","window":"5h","remainingFraction":0.25,"resetTime":"\(soon)"}]},
                {"displayName":"Other Models","buckets":[
                    {"bucketId":"other-5h","window":"5h","remainingFraction":1},
                    {"bucketId":"other-off","window":"daily","disabled":true}]}],
             "description":"An invented description"}}
            """.utf8)
        let antigravity = try! UsageFetch.antigravityReport(status: status, summary: summary)
        precondition(antigravity.plan == "Fixture Tier" && antigravity.credits == "1,250 AI credits"
                     && antigravity.meters.map(\.label) == ["Lark Models 5-hour", "Lark Models weekly", "Other Models 5-hour"]
                     && antigravity.meters.map { $0.usedPercent.rounded() } == [75, 40, 0]
                     && antigravity.meters[0].resetsAt.map { abs($0.timeIntervalSince(now) - 3_600) < 1 } == true,
                     "Antigravity's quota summary gives each group's 5-hour and weekly windows: \(antigravity.meters)")
        let perModel = try! UsageFetch.antigravityReport(status: status, summary: Data("not json".utf8))
        precondition(perModel.meters.map(\.label) == ["Lark One, Two", "Wren"] && perModel.meters.map(\.usedPercent) == [25, 100],
                     "Without a summary each quota shows once, with the models that share it; one with no fraction left is used up")
        precondition(UsageFetch.windowMinutes("5h") == 300 && UsageFetch.windowMinutes("weekly") == 10_080
                     && UsageFetch.windowMinutes("soon") == .max)
        precondition(UsageFetch.modelName("Model (X) B") == "Model (X) B" && UsageFetch.modelName("(High)") == "(High)"
                     && UsageFetch.groupLabel(["Kite 4 Neon", "Kite 4 Argon", "Helper"]) == "Kite 4 Neon, Argon, Helper")
        for parse in [{ _ = try UsageFetch.claudeReport(Data("[]".utf8), now: now) },
                      { _ = try UsageFetch.cursorReport(Data("nope".utf8)) },
                      { _ = try UsageFetch.antigravityReport(status: Data("{}".utf8), summary: nil) }] as [() throws -> Void] {
            do { try parse(); preconditionFailure("An answer in an unknown form should fail plainly") }
            catch let failure as UsageFetch.Failure { precondition(failure.text.hasSuffix("not in a form Side Eye knows")) }
            catch { preconditionFailure("\(error)") }
        }

        // Cursor's sign-in, sealed as Electron's safe storage seals it, with an invented password.
        let password = Data("invented password".utf8)
        let sealed = UsageFetch.safeStorageSeal("invented-token-123", password: password)!
        precondition(UsageFetch.safeStorageOpen(sealed, password: password) == "invented-token-123"
                     && UsageFetch.safeStorageOpen(sealed, password: Data("another".utf8)) != "invented-token-123"
                     && (try? UsageFetch.cursorToken("plain-invented-token")) == "plain-invented-token",
                     "Cursor's saved sign-in should open with its key and only with it")
        let storage = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        precondition(UsageFetch.cursorStored(home: home).token == nil
                     && UsageFetch.cursorStored(home: home).backend == UsageFetch.cursorDefaultBackend)
        let sealedValue = UsageFetch.cursorSafeStoragePrefix + sealed.base64EncodedString()
        for (address, expected) in [("https://api9.cursor.sh", "https://api9.cursor.sh"),
                                    ("https://cursor.sh.example.com", UsageFetch.cursorDefaultBackend.absoluteString),
                                    ("http://api2.cursor.sh", UsageFetch.cursorDefaultBackend.absoluteString)] {
            var database: OpaquePointer?
            precondition(sqlite3_open(storage.path, &database) == SQLITE_OK)
            sqlite3_exec(database, """
                DELETE FROM ItemTable WHERE key IN ('cursorAuth/accessToken', 'cursorAuth/storedServerBackendUrl');
                INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(sealedValue)');
                INSERT INTO ItemTable VALUES ('cursorAuth/storedServerBackendUrl', '\(address)');
                """, nil, nil, nil)
            sqlite3_close(database)
            let stored = UsageFetch.cursorStored(home: home)
            precondition(stored.token == sealedValue && stored.backend.absoluteString == expected,
                         "Only Cursor's own https servers get its sign-in: \(address)")
        }

        // Antigravity's server is found by the file it writes, and only while its process runs.
        let daemon = home.appending(path: AntigravityStore.folder).appending(path: "daemon")
        precondition(UsageFetch.antigravityServer(home: home) == nil)
        try! FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        try! #"{"pid":\#(ProcessInfo.processInfo.processIdentifier),"httpsPort":1,"httpPort":54321,"lsVersion":"0.0.0","csrfToken":"invented-csrf"}"#
            .write(to: daemon.appending(path: "hub_54321.json"), atomically: true, encoding: .utf8)
        precondition(UsageFetch.antigravityServer(home: home).map { $0.port == 54321 && $0.csrf == "invented-csrf" } == true)
        try! #"{"pid":999999,"httpPort":54322,"csrfToken":"invented-csrf"}"#
            .write(to: daemon.appending(path: "hub_54321.json"), atomically: true, encoding: .utf8)
        precondition(UsageFetch.antigravityServer(home: home) == nil, "A server whose process has ended is not asked")

        // A fetch under way, a failure and a switched-off fetch read plainly.
        let asking = UsageReport(source: .claude, note: "Asking Anthropic", canFetch: true)
        var failed = claude
        failed.note = "Anthropic refused Claude Code’s sign-in, open the app to renew it"
        let off = UsageReport(source: .antigravity, canFetch: true, offersFetch: true)
        let titles = UsageStore.lines([asking, failed, off], now: now).map { $0.trimmingCharacters(in: .whitespaces) }
        precondition(titles == ["Claude Code", "Asking Anthropic",
                                "Claude Code", UsageStore.meterText(claude.meters[0], now: now), UsageStore.meterText(claude.meters[1], now: now),
                                UsageStore.meterText(claude.meters[2], now: now), UsageStore.meterText(claude.meters[3], now: now),
                                "Extra usage: 25% of the monthly limit", failed.note!,
                                "As of " + UsageStore.timeText(now, now: now, saysAt: false),
                                "Antigravity", "Usage not stored on this Mac", "Show usage: " + UsageFetch.offerDetail(.antigravity)],
                     "Fetch states should read plainly: \(titles)")
        let failedItems = UsageLayout.items(failed, fetching: false)
        precondition(failedItems.last == .note(failed.note!, failed: true) && failedItems.filter { $0 == .offer }.isEmpty,
                     "A failed fetch keeps its last numbers and says why they are not newer")
        for source in UsageFetch.sources { precondition(!PreferencesView.usageFetchDetail(source).isEmpty) }
    }

    /// What Side Eye does while nobody is looking has to stay close to nothing. The Working mark turns
    /// without redrawing its window, and a chat that is still working gets no new summary until the
    /// sidebar is open.
    private static func checkIdleCost() {
        let mark = SpinnerView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        precondition(!mark.isTurning, "A mark in no window has nothing to turn for")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.contentView?.addSubview(mark)
        mark.syncTurn()
        precondition(mark.isTurning, "In a window the Working mark turns")
        mark.syncTurn()
        precondition(mark.isTurning)
        mark.turns = false
        mark.syncTurn()
        precondition(!mark.isTurning, "Reduce Motion keeps the mark still")
        mark.turns = true
        mark.syncTurn()
        mark.removeFromSuperview()
        precondition(!mark.isTurning, "A mark taken out of its window stops")
        let half = SpinnerView.halfDisc(in: CGRect(x: 0, y: 0, width: 10, height: 10)).boundingBoxOfPath
        precondition(abs(half.minX - 5) < 0.01 && abs(half.maxX - 10) < 0.01 && abs(half.height - 10) < 0.01,
                     "At rest the mark shows the right half of its disc")

        for status in [SessionStatus.ready, .needsInput] {
            precondition(SessionSummaryProvider.summarizesNow(status, watching: false, hasSentence: true),
                         "A chat that finished or is waiting gets its summary at once, for its nudge")
        }
        for status in [SessionStatus.working, .idle, .unknown] {
            precondition(!SessionSummaryProvider.summarizesNow(status, watching: false, hasSentence: true)
                         && SessionSummaryProvider.summarizesNow(status, watching: true, hasSentence: true),
                         "A chat that is working gets a new summary only while the sidebar is open")
            precondition(SessionSummaryProvider.summarizesNow(status, watching: false, hasSentence: false),
                         "A chat that turns up gets one summary, so an opening sidebar has it to show")
        }

        checkWorkingSentenceCarries()

        precondition(SessionSummaryProvider.asksModel(sameEvidence: false, settled: true, mayReadTranscript: true)
                     && SessionSummaryProvider.asksModel(sameEvidence: true, settled: false, mayReadTranscript: true),
                     "New evidence, or a model that could not be reached, is worth asking about")
        precondition(!SessionSummaryProvider.asksModel(sameEvidence: true, settled: true, mayReadTranscript: true)
                     && !SessionSummaryProvider.asksModel(sameEvidence: true, settled: false, mayReadTranscript: false),
                     "The model is asked about the same evidence once, even when it had nothing to show")
        precondition(SessionSummaryProvider.refreshDelay(.working, quietLooks: 0) == 12
                     && SessionSummaryProvider.refreshDelay(.working, quietLooks: 9) == 12,
                     "A working chat keeps being read while the sidebar is open")
        precondition(SessionSummaryProvider.refreshDelay(.ready, quietLooks: 0) == 30
                     && SessionSummaryProvider.refreshDelay(.ready, quietLooks: 2) == 120
                     && SessionSummaryProvider.refreshDelay(.ready, quietLooks: 40) == 480
                     && SessionSummaryProvider.refreshDelay(.needsInput, quietLooks: 1) == 24,
                     "A chat where nothing changes is looked at less and less often")
        precondition(SessionSummaryProvider.refreshDelay(.working, quietLooks: 0, modelSeconds: 0.4) == 12
                     && SessionSummaryProvider.refreshDelay(.working, quietLooks: 0, modelSeconds: 3) == 60
                     && SessionSummaryProvider.refreshDelay(.working, quietLooks: 0, modelSeconds: 30) == 120
                     && SessionSummaryProvider.refreshDelay(.ready, quietLooks: 0, modelSeconds: 30) == 30,
                     "A slow model writes a working chat's sentence less often, and no other chat's later")
        precondition(LocalSummaryEngine.pause(afterFailures: 0) == 0 && LocalSummaryEngine.pause(afterFailures: 1) == 0
                     && LocalSummaryEngine.pause(afterFailures: 2) == 300
                     && LocalSummaryEngine.pause(afterFailures: 4) == 1200
                     && LocalSummaryEngine.pause(afterFailures: 30) == 7200,
                     "A model that keeps failing is left alone for longer each time, up to two hours")

        let file = { (pid: Int, status: String?, kind: String) -> Data in
            var fields: [String: Any] = ["pid": pid, "sessionId": "session-\(pid)", "cwd": "/tmp/harbor",
                                         "startedAt": 1_000, "kind": kind]
            fields["status"] = status
            return try! JSONSerialization.data(withJSONObject: fields)
        }
        let list = { (agents: [[String: Any]]) -> Data in try! JSONSerialization.data(withJSONObject: agents) }
        let plain: [String: Any] = ["kind": "interactive", "cwd": "/tmp/harbor", "startedAt": 1_000,
                                    "sessionId": "session-41", "pid": 41, "status": "busy"]
        precondition(!ClaudeProvider.agentListAdds(list: list([plain]), sessionFiles: [file(41, "busy", "interactive")])
                     && !ClaudeProvider.agentListAdds(list: list([]), sessionFiles: []),
                     "A list that repeats the session files adds nothing")
        var background = plain
        background["kind"] = "background"
        var elsewhere = plain
        elsewhere["pid"] = 42
        precondition(ClaudeProvider.agentListAdds(list: list([background]), sessionFiles: [file(41, "busy", "interactive")])
                     && ClaudeProvider.agentListAdds(list: list([elsewhere]), sessionFiles: [file(41, "busy", "interactive")])
                     && ClaudeProvider.agentListAdds(list: list([plain]), sessionFiles: [file(41, nil, "interactive")])
                     && ClaudeProvider.agentListAdds(list: list([]), sessionFiles: [file(41, "busy", "background")]),
                     "Background agents, sessions without a file and files without a status need the list")
        precondition(ClaudeProvider.agentListInterval(addsToFiles: true, sinceFilesChanged: 900, failures: 0) == 8
                     && ClaudeProvider.agentListInterval(addsToFiles: false, sinceFilesChanged: 5, failures: 0) == 8
                     && ClaudeProvider.agentListInterval(addsToFiles: false, sinceFilesChanged: 900, failures: 2) == 8
                     && ClaudeProvider.agentListInterval(addsToFiles: false, sinceFilesChanged: 900, failures: 0) == 60
                     && ClaudeProvider.agentListInterval(addsToFiles: false, sinceFilesChanged: 900, failures: 9) == 60,
                     "The claude command is asked often only while its answer can differ from the files")
    }

    /// With the sidebar closed, a working chat is given one line when it turns up and keeps it through
    /// later messages. The line does not follow the chat into its next state.
    private static func checkWorkingSentenceCarries() {
        let suite = "side-eye.summary-check.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("side-eye-summary-check-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let provider = SessionSummaryProvider(defaults: defaults,
                                              reader: SessionEvidenceReader(home: home, codexHome: home))
        let now = Date()
        let first = sample("carry", .codex, "Harbor signup copy", .working, now, activityID: "1")
        precondition(provider.annotate([first]).first?.stateSummary == nil)
        let deadline = Date().addingTimeInterval(5)
        while provider.cachedSummaries(for: [first]).first?.stateSummary == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let line = provider.cachedSummaries(for: [first]).first?.stateSummary
        precondition(line?.contains("Harbor signup copy") == true, "A chat that turns up working gets a line with the sidebar closed")

        let next = sample("carry", .codex, "Harbor pricing page", .working, now, activityID: "2")
        precondition(provider.annotate([next]).first?.stateSummary == line,
                     "A new message keeps the working chat's line instead of blanking it")
        Thread.sleep(forTimeInterval: 0.2)
        precondition(provider.cachedSummaries(for: [next]).first?.stateSummary == line,
                     "With the sidebar closed the line of a working chat is not written again")

        let done = sample("carry", .codex, "Harbor pricing page", .ready, now, activityID: "3")
        precondition(provider.annotate([done]).first?.stateSummary != line,
                     "A finished chat does not show the line it had while working")
    }

    private static func checkFirstLaunch() {
        let suite = "side-eye.first-launch-check.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }
        let first = FirstLaunch.begin(in: defaults)
        precondition(first.showsWelcome && first.isNewUser, "A first launch should welcome a newcomer")
        defaults.set(Data([1]), forKey: "sessionHistory")
        let second = FirstLaunch.begin(in: defaults)
        precondition(second.showsWelcome, "A welcome nobody closed should come back at the next launch")
        precondition(!second.isNewUser, "Only the very first launch turns on Open at login")
        FirstLaunch.welcomeClosed(in: defaults)
        precondition(!FirstLaunch.begin(in: defaults).showsWelcome, "A closed welcome should stay closed")

        let earlierSuite = "side-eye.first-launch-check.\(UUID().uuidString)"
        guard let earlier = UserDefaults(suiteName: earlierSuite) else { preconditionFailure("Missing test preferences") }
        defer { discard(earlier, suite: earlierSuite) }
        earlier.set(Data([1]), forKey: "sessionHistory")
        let upgraded = FirstLaunch.begin(in: earlier)
        precondition(!upgraded.showsWelcome && !upgraded.isNewUser, "Someone with saved chats is not new")
    }

    /// A downloaded model is kept only if it is byte for byte the expected file, and getting one turns
    /// summaries on. This fetches a small made-up file from disk, so the check needs no network.
    private static func checkSummaryModelDownload() {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("side-eye-model-" + UUID().uuidString, isDirectory: true)
        try! files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }

        let source = folder.appendingPathComponent("source.bin")
        let bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try! bytes.write(to: source)
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var file = SummaryModel(source: source, sha256: checksum, byteCount: Int64(bytes.count),
                                downloaded: folder.appendingPathComponent("Models/model.gguf"), bundled: nil)
        var wrong = file
        wrong.sha256 = String(repeating: "0", count: 64)
        var short = file
        short.byteCount -= 1
        precondition(file.matches(source) && !wrong.matches(source) && !short.matches(source),
                     "Only a file with the expected size and checksum is the model")
        file.sha256 = checksum.uppercased()
        precondition(file.matches(source) && file.installed == nil && !file.isRemovable)
        precondition(SummaryModel.pinned.sizeText == "1.1 GB" && SummaryModel.sizeText(412_300_000) == "412 MB")
        precondition(SummaryModel.pinned.source.scheme == "https" && SummaryModel.pinned.sha256.count == 64)
        precondition(SummaryModel.pinned.source.lastPathComponent.hasPrefix(SummaryModel.name + "-"),
                     "The model Side Eye names should be the one it downloads")
        let servers = LocalSummaryEngine.serverCandidates(app: URL(fileURLWithPath: "/Applications/Side Eye.app"))
        precondition(servers.first?.path == "/Applications/Side Eye.app/Contents/Helpers/llama-server" && servers.count == 3,
                     "A server inside the app comes before Homebrew's")

        /// Lets the download's events, which arrive on the main actor, through while this check waits.
        func wait(for settings: PreferencesModel, until done: (SummaryModelState) -> Bool) {
            let deadline = Date().addingTimeInterval(20)
            while !done(settings.summaryModel), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(done(settings.summaryModel), "The download never ended: \(settings.summaryModel)")
        }

        let settings = PreferencesModel(store: SessionStore(defaults: nil), defaults: nil)
        settings.summaryModelFile = wrong
        settings.refreshSystemState()
        precondition(settings.summaryModel == .missing && !settings.localPreviewsEnabled)
        settings.downloadSummaryModel()
        wait(for: settings) { if case .failed = $0 { return true } else { return false } }
        precondition(!files.fileExists(atPath: wrong.downloaded.path)
                     && !files.fileExists(atPath: wrong.downloaded.appendingPathExtension("download").path),
                     "A download that fails the check should leave nothing behind")
        precondition(!settings.localPreviewsEnabled, "A refused download must not turn summaries on")
        settings.refreshSystemState()
        guard case .failed = settings.summaryModel else { preconditionFailure("A failure should stay on screen") }
        settings.downloadSummaryModel()
        guard case .downloading = settings.summaryModel else { preconditionFailure("Try Again should start over") }
        wait(for: settings) { if case .failed = $0 { return true } else { return false } }
        settings.cancelSummaryModelDownload()
        precondition(settings.summaryModel == .missing)

        settings.summaryModelFile = file
        settings.downloadSummaryModel()
        guard case .downloading = settings.summaryModel else { preconditionFailure("Download should start at once") }
        wait(for: settings) { $0 == .ready }
        precondition(file.matches(file.downloaded) && file.installed == file.downloaded && settings.canRemoveSummaryModel)
        precondition(settings.localPreviewsEnabled, "Getting the model should turn summaries on")
        settings.removeSummaryModel()
        precondition(settings.summaryModel == .missing && !settings.localPreviewsEnabled
                     && !files.fileExists(atPath: file.downloaded.path), "Removing the model turns summaries off")
    }

    /// A detail line has to say more than the chat's title does. And a Cursor cloud chat whose copy on
    /// this Mac is behind the cloud still names the newest request that copy holds. A chat that Cursor 3
    /// keeps in its own store is read from there: what you last asked and what the agent told you.
    private static func checkDetailLines(now: Date) {
        precondition(LocalSummaryEngine.addsNothing(to: "Harbor", "Working on Harbor chat status.")
                     && LocalSummaryEngine.addsNothing(to: "Harbor", "Working on a Harbor chat status list.")
                     && LocalSummaryEngine.addsNothing(to: nil, "Working on the user’s latest request."),
                     "A line made of the title and filler words should be turned down")
        precondition(!LocalSummaryEngine.addsNothing(to: "Harbor", "Drafting the onboarding emails for Harbor.")
                     && !LocalSummaryEngine.addsNothing(to: "Harbor", "Working on Harbor signup copy."),
                     "A line that names the work should be kept")

        // A finished chat's summary is written from its reply alone. Next to the reply, an app's own
        // report that the turn completed came back as the summary in place of what was done.
        let reported = SessionEvidence(latestRequest: "Tidy the export sheet.", latestOutcome: "The export sheet spacing is fixed.",
                                       activityContext: "Codex reports that the latest turn completed.")
        precondition(LocalSummaryEngine.evidenceFields(status: .ready, title: "Harbor", evidence: reported)
                        == ["chat title": "Harbor", "latest assistant reply": "The export sheet spacing is fixed."],
                     "A finished chat with a reply should be summarized from the reply alone")
        var unanswered = reported
        unanswered.latestOutcome = nil
        precondition(LocalSummaryEngine.evidenceFields(status: .ready, title: "Harbor", evidence: unanswered)?["live activity"]
                        == "Codex reports that the latest turn completed."
                     && LocalSummaryEngine.evidenceFields(status: .working, title: "Harbor", evidence: reported)
                        == ["chat title": "Harbor", "latest user request": "Tidy the export sheet.",
                            "live activity": "Codex reports that the latest turn completed."],
                     "Without a reply, and during a run, what the app reports is still evidence")
        var pending = reported
        pending.pendingAction = "Review the open pull request."
        precondition(LocalSummaryEngine.evidenceFields(status: .ready, title: "Harbor", evidence: pending)
                        == ["chat title": "Harbor", "latest assistant reply": "The export sheet spacing is fixed.",
                            "remaining action, still to do": "Review the open pull request."]
                     && LocalSummaryEngine.evidenceFields(status: .ready, title: "Harbor", evidence: SessionEvidence()) == nil,
                     "A remaining action stays beside the reply, and no evidence is no input")

        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-cursor-cloud-" + UUID().uuidString, isDirectory: true)
        let storage = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage", isDirectory: true)
        try! files.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let agent = "bc-harbor-1"
        let cachedAt = Int64(now.timeIntervalSince1970 * 1000) - 120_000
        // Newest first, the way Cursor's transcript index writes a cloud chat.
        let transcript = """
            assistant:
            The subject lines are drafted and the body comes next.

            user:
            Draft the welcome email for new signups.

            assistant:
            The signup form is live.

            user:
            Ship the signup form.
            """
        // What Cursor 2's index holds for a chat that Cursor 3 has since moved to its own store.
        let oldCopy = "assistant:\nThe old index says the ferry left.\n\nuser:\nWhen does the ferry leave?"
        createFixtureDatabase(at: storage.appendingPathComponent("state.vscdb"), sql: """
            CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);
            INSERT INTO ItemTable VALUES ('glass.lastSignedInAuthId', 'account-1'),
                ('cloudAgentRepository.agents.account-1', '[{"bcId":"\(agent)","workflowStatus":1,"status":1},
                    {"bcId":"bc-quay-1","workflowStatus":2,"status":2,"filesChanged":3}]');
            """)
        createFixtureDatabase(at: storage.appendingPathComponent("conversation-search.db"), sql: """
            CREATE TABLE conversations (id TEXT, source TEXT, updated_at INTEGER, fts_rowid INTEGER, is_archived INTEGER);
            CREATE TABLE conversation_fts (body TEXT);
            INSERT INTO conversation_fts (rowid, body) VALUES (1, '\(transcript)');
            INSERT INTO conversations VALUES ('\(agent)', 'cloud-cache', \(cachedAt), 1, 0);
            INSERT INTO conversation_fts (rowid, body) VALUES (2, '\(oldCopy)');
            INSERT INTO conversations VALUES ('bc-quay-1', 'cloud-cache', \(cachedAt + 600_000), 2, 0);
            """)

        func chat(_ status: SessionStatus, lastActivity: Int64) -> Session {
            Session(id: "cursor:" + agent, source: .cursor, title: "Harbor", status: status, updatedAt: now,
                    route: .url("cursor://anysphere.cursor-deeplink/background-agent?bcId=" + agent),
                    activityID: String(lastActivity))
        }
        let reader = SessionEvidenceReader(home: home, codexHome: home)
        let behind = reader.read(chat(.working, lastActivity: cachedAt + 120_000), includeTranscript: true)
        precondition(behind.latestRequest?.contains("welcome email") == true
                     && behind.activityContext?.contains("the body comes next") == true
                     && behind.activityContext?.contains("Earlier cached") != true && behind.latestOutcome == nil,
                     "A running cloud chat whose copy is behind should still name its newest request, got \(behind)")
        let finishedBehind = reader.read(chat(.ready, lastActivity: cachedAt + 120_000), includeTranscript: true)
        precondition(finishedBehind.latestRequest == nil && finishedBehind.latestOutcome == nil,
                     "A copy that is behind cannot say what came of a finished run")
        let finishedCurrent = reader.read(chat(.ready, lastActivity: cachedAt), includeTranscript: true)
        precondition(finishedCurrent.latestRequest?.contains("welcome email") == true
                     && finishedCurrent.latestOutcome?.contains("subject lines are drafted") == true,
                     "A copy that has caught up should give the request and the final reply")

        // Cursor 3's store. A cloud agent answers with its message tool, so those messages are the reply.
        let quay = "bc-quay-1"
        let ended = Double(cachedAt)
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value
            var bytes: [UInt8] = []
            repeat {
                bytes.append(UInt8(value & 0x7f) | (value > 0x7f ? 0x80 : 0))
                value >>= 7
            } while value > 0
            return bytes
        }
        func part(_ number: Int, _ bytes: [UInt8]) -> [UInt8] { varint(UInt64(number << 3 | 2)) + varint(UInt64(bytes.count)) + bytes }
        func part(_ number: Int, _ text: String) -> [UInt8] { part(number, Array(text.utf8)) }
        func flag(_ number: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(number << 3)) + varint(value) }
        func says(_ text: String) -> [UInt8] { part(1, part(1, text) + flag(2, 1_796_000_000_000)) }
        func thinks(_ text: String) -> [UInt8] { part(3, part(1, text) + flag(2, 5)) }
        func searches(_ text: String) -> [UInt8] { part(2, part(18, part(1, part(1, text))) + part(57, "call-1")) }
        func sends(_ text: String, asking question: String? = nil) -> [UInt8] {
            let arguments = part(1, part(1, text)) + (question.map { part(6, part(1, "q1") + part(2, $0)) } ?? [])
            return part(2, part(55, part(1, arguments) + part(2, part(1, flag(1, 1_796_000_000_000)))) + part(57, "call-2"))
        }
        let store = home.appendingPathComponent("Library/Application Support/Cursor/molten/cloud-blobs/account-1", isDirectory: true)
        var filed: UInt8 = 0
        func file(_ bytes: [UInt8]) -> [UInt8] {
            filed += 1
            let hash = [filed] + [UInt8](repeating: 0xab, count: 31)
            let name = hash.map { String(format: "%02x", $0) }.joined()
            let folder = store.appendingPathComponent(String(name.prefix(2)), isDirectory: true)
            try! files.createDirectory(at: folder, withIntermediateDirectories: true)
            try! Data(bytes).write(to: folder.appendingPathComponent(name))
            return hash
        }
        func turn(_ request: String, simulated: Bool = false, _ steps: [[UInt8]]) -> [UInt8] {
            let user = file(part(1, request) + part(2, "message-1") + (simulated ? flag(5, 1) : []) + flag(25, 1_796_000_000_000))
            return file(part(1, part(1, user) + steps.reduce([]) { $0 + part(2, file($1)) } + part(3, "run-1") + flag(5, 12)))
        }
        func number(_ value: Double) -> [UInt8] { withUnsafeBytes(of: value.bitPattern.littleEndian) { Array($0) } }
        func list(_ turns: [[UInt8]], lastTook: Double, lastEnded: Double) -> [UInt8] {
            let times = turns.indices.flatMap { number($0 == turns.count - 1 ? lastTook : 1_000) + number($0 == turns.count - 1 ? lastEnded : lastEnded - 600_000) }
            return number(lastEnded) + withUnsafeBytes(of: UInt32(turns.count).littleEndian) { Array($0) } + turns.flatMap { $0 } + times
        }
        let turns = [
            turn("Book the quay for Saturday.", [says("The harbour office opens at eight.")]),
            turn("Ask the harbour master about berth nine.",
                 [thinks("Private planning about berths."), searches("berth nine availability"), sends("Berth nine is free until noon.")]),
            // Cursor starts a turn of its own when background work ends. The request is still the one before.
            turn("Background work finished.", simulated: true,
                 [sends("The mooring fee is twelve pounds.", asking: "Shall I pay it now?"), says("Sent.")]),
        ]
        let turnsFile = store.appendingPathComponent("turns", isDirectory: true).appendingPathComponent(quay)
        try! files.createDirectory(at: turnsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(list(turns, lastTook: 4_000, lastEnded: ended)).write(to: turnsFile)

        let stored = CursorAgentStore.latestTurn(of: quay, home: home)
        precondition(stored == CursorAgentStore.Turn(
            request: "Ask the harbour master about berth nine.",
            messages: ["Berth nine is free until noon.", "The mooring fee is twelve pounds.\nShall I pay it now?", "Sent."],
            startedAt: ended - 4_000, endedAt: ended),
            "The store should give the newest request of yours and what the agent told you since, got \(String(describing: stored))")
        func quayChat(_ status: SessionStatus, lastActivity: Int64) -> Session {
            Session(id: "cursor:" + quay, source: .cursor, title: "Quay", status: status, updatedAt: now,
                    route: .url("cursor://anysphere.cursor-deeplink/background-agent?bcId=" + quay),
                    activityID: String(lastActivity))
        }
        let answered = reader.read(quayChat(.ready, lastActivity: cachedAt), includeTranscript: true)
        precondition(answered.latestRequest == "Ask the harbour master about berth nine."
                     && answered.latestOutcome == "Berth nine is free until noon.\n\nThe mooring fee is twelve pounds.\nShall I pay it now?\n\nSent."
                     && answered.activityContext == "Cursor records changes to 3 files.",
                     "A finished cloud chat should show what the agent said, not that the run finished, got \(answered)")
        let newerRun = reader.read(quayChat(.ready, lastActivity: cachedAt + 120_000), includeTranscript: true)
        precondition(newerRun.latestRequest == nil && newerRun.latestOutcome == nil
                     && newerRun.activityContext == "Cursor reports the cloud run finished. Cursor records changes to 3 files.",
                     "A stored turn older than the finished run says nothing about it, and the old index is not asked, got \(newerRun)")
        let running = reader.read(quayChat(.working, lastActivity: cachedAt + 120_000), includeTranscript: true)
        precondition(running.latestRequest == nil && running.latestOutcome == nil
                     && running.activityContext == "Cursor records changes to 3 files.",
                     "During a run the stored turn is the one before, and the run is not called finished, got \(running)")
        let runningStored = reader.read(quayChat(.working, lastActivity: cachedAt - 4_000), includeTranscript: true)
        precondition(runningStored.latestRequest == "Ask the harbour master about berth nine."
                     && runningStored.activityContext == "Cursor records changes to 3 files. Cursor’s latest progress message: Sent."
                     && runningStored.latestOutcome == nil,
                     "A stored turn that began with the run is that run, got \(runningStored)")
        let unread = reader.read(quayChat(.ready, lastActivity: cachedAt), includeTranscript: false)
        precondition(unread.latestRequest == nil && unread.latestOutcome == nil,
                     "With previews off no message is read")

        // A list cut short, or one that counts more turns than it holds, is no list: the old index answers.
        precondition(CursorAgentStore.turnList([]) == nil && CursorAgentStore.turnList(Array(list(turns, lastTook: 1, lastEnded: ended).dropLast())) == nil
                     && CursorAgentStore.fields([0x0a, 0x7f, 1]).isEmpty && CursorAgentStore.fields([0xff, 0xff, 0xff]).isEmpty
                     && CursorAgentStore.message(thinks("Private planning.")) == nil && CursorAgentStore.message([]) == nil,
                     "Broken store files should read as nothing")
        try! Data(list(turns, lastTook: 4_000, lastEnded: ended).dropLast(3)).write(to: turnsFile)
        let fromIndex = reader.read(quayChat(.ready, lastActivity: cachedAt), includeTranscript: true)
        precondition(fromIndex.latestOutcome == "The old index says the ferry left."
                     && fromIndex.latestRequest == "When does the ferry leave?",
                     "A chat the store cannot give should still be read from the old index, got \(fromIndex)")
    }

    /// Cursor's agents window saves its roster in a Chromium localStorage folder. The reader has to
    /// find the newest copy across that folder's files and turn each row into the right kind of chat.
    private static func checkCursorRoster(now: Date) {
        // Snappy: three literal bytes, a copy that runs into itself, then a copy with a two-byte distance.
        precondition(LevelDBReader.snappyDecompress([12, 0x08, 97, 98, 99, 0x15, 3], limit: 100) == Array("abcabcabcabc".utf8)
                     && LevelDBReader.snappyDecompress([6, 0x08, 97, 98, 99, 0x0a, 3, 0], limit: 100) == Array("abcabc".utf8),
                     "Snappy copies should repeat earlier output")
        precondition(LevelDBReader.snappyDecompress([6, 0x08, 97, 98, 99, 0x0a, 9, 0], limit: 100) == nil
                     && LevelDBReader.snappyDecompress([12, 0x08, 97, 98, 99], limit: 100) == nil
                     && LevelDBReader.snappyDecompress([12, 0x08, 97, 98, 99, 0x15, 3], limit: 8) == nil,
                     "Damaged or oversized Snappy data should be turned down, not read past its end")

        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-cursor-roster-" + UUID().uuidString, isDirectory: true)
        let folder = home.appendingPathComponent(DesktopProvider.cursorRosterFolder, isDirectory: true)
        let storage = home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage", isDirectory: true)
        try! files.createDirectory(at: folder, withIntermediateDirectories: true)
        try! files.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        let suite = "side-eye-cursor-roster-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }

        let key = Array("_\(DesktopProvider.cursorRosterOrigin)".utf8) + [0, 1] + Array(DesktopProvider.cursorRosterKey.utf8)
        let stamp = Int64(now.timeIntervalSince1970 * 1000)
        func row(_ id: String, _ title: String, _ status: String = "idle", host: String = "local", age: Int64 = 60_000,
                 running: String? = nil, unread: Bool = false, source: String = "desktop", extra: String = "") -> String {
            let turn = running.map { "\"\($0)\"" } ?? "null"
            return "{\"hostId\":\"\(host)\",\"sessionId\":\"\(id)\",\"title\":\"\(title)\",\"status\":\"\(status)\","
                + "\"updatedAtMs\":\(stamp - age),\"runningTurnId\":\(turn),\"archived\":false,\"unread\":\(unread),"
                + "\"source\":\"\(source)\"\(extra)}"
        }
        func roster(_ rows: [String]) -> [UInt8] {
            let json = "{\"shape\":\"sessionId,status\",\"snapshot\":{\"connection\":{\"kind\":\"connected\"},"
                + "\"agents\":[\(rows.joined(separator: ","))],\"workspaces\":[]}}"
            // Chromium marks a value with a zero byte when it stores it as UTF-16.
            return [0] + Array(("account-1\n" + json).data(using: .utf16LittleEndian)!)
        }
        // Enough archived rows to push the roster across several of the log's 32 KB blocks.
        let filler = (0..<700).map { row("filler-\($0)", "Old harbor note \($0)", age: 600_000)
            .replacingOccurrences(of: "\"archived\":false", with: "\"archived\":true") }
        let earlier = roster([row("bc-harbor-1", "Harbor signup form", host: "cloud", age: 900_000)])
        let current = roster([
            row("bc-harbor-1", "Harbor signup form", "running", host: "cloud", running: "turn-7"),
            row("tide-1", "Tide table import", "awaiting-input"),
            row("lighthouse-1", "Lighthouse copy", unread: true),
            row("ferry-1", "Ferry timetable"),
            row("buoy-1", "", extra: ",\"noTurnRan\":true"),
            row("bc-parked-1", "Parked dock survey", host: "cloud", running: "cloud-parked"),
            row("claude-code-1", "Signup email draft", source: "third_party"),
            row("worker-1", "Harbor worker", extra: ",\"parentId\":\"bc-harbor-1\""),
            row("draft-1", "Unsent note", extra: ",\"draft\":true"),
            row("stale-1", "Last week's tide table", age: 3 * 86_400_000),
            row("bc-quay-1", "Quay repaint", host: "cloud", age: 3_600_000).replacingOccurrences(of: "\"archived\":false", with: "\"archived\":true"),
            row("bc-breakwater-1", "Breakwater audit", host: "cloud"),
            row("bc-mooring-1", "Mooring fees", host: "cloud"),
            row("bc-slipway-1", "Slipway photos", "running", host: "cloud", running: "turn-3"),
            row("bc-anchor-1", "Anchor chain order", "running", host: "cloud", running: "turn-4"),
            // A project's lead whose own turn is over while the project's workers, which the roster does
            // not list, carry on; a chat whose subagents run on, or wait for you.
            row("bc-dock-1", "Dock project", host: "cloud", extra: ",\"projectWorkersRunning\":true,\"usesTrackedTasks\":true"),
            row("bc-crane-1", "Crane project", host: "cloud", extra: ",\"projectWorkersRunning\":true,\"waitingWorkerIds\":[\"worker-9\"]"),
            row("net-1", "Net mending", extra: ",\"subagentsRunning\":true"),
            row("rope-1", "Rope splicing", extra: ",\"subagentsRunning\":true,\"subagentsWaiting\":true"),
            "{\"sessionId\":7,\"title\":\"Row in a shape this app does not know\"}",
        ] + filler)
        precondition(current.count > 100_000, "The fixture should span several log blocks")
        // Beside the roster Cursor saves its cloud agents, each with a phase, as Latin-1.
        let cloudKey = Array("_\(DesktopProvider.cursorRosterOrigin)".utf8) + [0, 1] + Array(DesktopProvider.cursorCloudKey.utf8)
        let cloud: [UInt8] = [1] + Array(("account-1\n{\"shape\":\"phase,sessionId\",\"agents\":["
            + "{\"sessionId\":\"bc-breakwater-1\",\"phase\":\"running\",\"repo\":\"harbor/office\"},"
            + "{\"sessionId\":\"bc-mooring-1\",\"phase\":\"starting\"},"
            + "{\"sessionId\":\"bc-slipway-1\",\"phase\":\"ready\"},"
            + "{\"sessionId\":\"bc-anchor-1\",\"phase\":\"error\"},"
            + "{\"sessionId\":\"bc-dock-1\",\"phase\":\"ready\"},"
            + "{\"sessionId\":\"ferry-1\",\"phase\":\"running\"},"
            + "{\"sessionId\":7,\"phase\":\"running\"},{\"sessionId\":\"bc-parked-1\"},\"not an agent\"]}").utf8)

        // An older copy sits in a sorted table, compressed; the newest is still in the log.
        try! Data(fixtureLevelTable([(key, 5, earlier), (Array("_other".utf8), 6, [1, 120])])).write(to: folder.appendingPathComponent("000005.ldb"))
        try! Data(fixtureLevelLog([(7, [(Array("_other".utf8), [1, 121])]), (9, [(key, current), (cloudKey, cloud)])])).write(to: folder.appendingPathComponent("000007.log"))
        precondition(LevelDBReader.values(for: [cloudKey, Array("_missing".utf8), key], in: folder) == [cloud, nil, current],
                     "Several keys read in one pass should each get their own newest value")
        precondition(DesktopProvider.cursorCloudPhases(in: "account-1\n{\"agents\":[]}") == [:]
                     && DesktopProvider.cursorCloudPhases(in: "account-1\n{\"agents\":") == nil)
        precondition(LevelDBReader.value(for: key, in: folder) == current
                     && LevelDBReader.value(for: Array("_other".utf8), in: folder) == [1, 121]
                     && LevelDBReader.value(for: Array("_missing".utf8), in: folder) == nil,
                     "The newest write of a key should win, whichever file holds it")
        try! Data(fixtureLevelLog([(3, [(key, [1, 120])])])).write(to: folder.appendingPathComponent("000003.log"))
        precondition(LevelDBReader.value(for: key, in: folder) == current, "An older log should not win over a newer one")
        try! files.removeItem(at: folder.appendingPathComponent("000003.log"))
        precondition(LevelDBReader.localStorageText(key: DesktopProvider.cursorRosterKey, origin: DesktopProvider.cursorRosterOrigin,
                                                    in: folder)?.hasPrefix("account-1\n{") == true)

        // The editor's older list knows the same cloud agent from before, one the roster has not got,
        // and one that has since been archived in the agents window.
        createFixtureDatabase(at: storage.appendingPathComponent("state.vscdb"), sql: """
            CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB);
            INSERT INTO ItemTable VALUES ('glass.lastSignedInAuthId', 'account-1'),
                ('cloudAgentRepository.agents.account-1', '[
                    {"bcId":"bc-harbor-1","name":"Harbor signup form","workflowStatus":2,"status":2,"updatedAt":\(stamp - 7_200_000)},
                    {"bcId":"bc-pier-1","name":"Pier lighting plan","workflowStatus":1,"status":1,"updatedAt":\(stamp - 30_000)},
                    {"bcId":"bc-quay-1","name":"Quay repaint","workflowStatus":2,"status":2,"updatedAt":\(stamp - 7_200_000)}]');
            """)

        final class Flag: @unchecked Sendable { var open = true }
        let cursor = Flag()
        let provider = DesktopProvider(home: home, defaults: defaults, cursorIsOpen: { cursor.open })
        defaults.set(false, forKey: Source.grok.enabledKey)
        var chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(Set(chats.keys) == ["cursor:bc-harbor-1", "cursor:tide-1", "cursor:lighthouse-1", "cursor:ferry-1",
                                         "cursor:buoy-1", "cursor:bc-parked-1", "cursor:bc-pier-1", "cursor:bc-breakwater-1",
                                         "cursor:bc-mooring-1", "cursor:bc-slipway-1", "cursor:bc-anchor-1", "cursor:bc-dock-1",
                                         "cursor:bc-crane-1", "cursor:net-1", "cursor:rope-1"],
                     "Archived rows, drafts, workers, other apps' chats, old chats and unreadable rows stay out, got \(chats.keys.sorted())")
        precondition(chats["cursor:bc-quay-1"] == nil, "A chat archived in the agents window should not come back from the editor's list")
        let harbor = chats["cursor:bc-harbor-1"]!
        precondition(harbor.status == .working && harbor.detail == "Cloud agent" && harbor.title == "Harbor signup form"
                     && harbor.route == .url("cursor://anysphere.cursor-deeplink/background-agent?bcId=bc-harbor-1"),
                     "A running cloud agent should come from the roster, not the editor's older list, got \(harbor)")
        precondition(chats["cursor:tide-1"]?.status == .needsInput
                     && chats["cursor:tide-1"]?.route == .url("cursor://anysphere.cursor-deeplink/agent?id=tide-1"))
        precondition(chats["cursor:lighthouse-1"]?.status == .ready && chats["cursor:lighthouse-1"]?.reviewedBySource == nil,
                     "An unread reply needs review")
        precondition(chats["cursor:ferry-1"]?.status == .ready && chats["cursor:ferry-1"]?.reviewedBySource == true,
                     "A reply you read in Cursor stays in Review, marked read")
        precondition(chats["cursor:buoy-1"]?.status == .idle && chats["cursor:buoy-1"]?.title == "Cursor chat")
        precondition(chats["cursor:bc-parked-1"]?.status == .ready, "A parked cloud agent is not running")
        precondition(chats["cursor:bc-pier-1"]?.status == .working, "A chat only the editor's list knows still shows")
        precondition(chats["cursor:bc-breakwater-1"]?.status == .working && chats["cursor:bc-mooring-1"]?.status == .working,
                     "A cloud agent whose phase is running or starting is working, though the roster still calls it idle")
        precondition(chats["cursor:bc-slipway-1"]?.status == .ready,
                     "A cloud agent whose phase is ready has finished, though the roster still calls it running")
        precondition(chats["cursor:bc-anchor-1"]?.status == .working, "Any other phase leaves the roster to say")
        precondition(chats["cursor:ferry-1"]?.status == .ready, "A phase is only for cloud agents")
        precondition(chats["cursor:bc-dock-1"]?.status == .working && chats["cursor:net-1"]?.status == .working,
                     "A chat whose project workers or subagents still run is working, though its own turn is over")
        precondition(chats["cursor:bc-crane-1"]?.status == .needsInput && chats["cursor:rope-1"]?.status == .needsInput,
                     "A chat with a worker or subagent waiting for you needs you")

        // With Cursor closed nobody keeps the roster current, so "running" is no longer known to be true.
        cursor.open = false
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chats["cursor:bc-harbor-1"]?.status == .unknown && chats["cursor:tide-1"]?.status == .needsInput
                     && chats["cursor:bc-dock-1"]?.status == .unknown
                     && chats["cursor:ferry-1"]?.status == .ready && chats["cursor:bc-breakwater-1"]?.status == .unknown)
        cursor.open = true

        // Cursor saves a new roster: the run has finished and its reply is unread.
        let finished = roster([row("bc-harbor-1", "Harbor signup form", host: "cloud", age: 0, unread: true)])
        try! Data(fixtureLevelLog([(7, [(Array("_other".utf8), [1, 121])]), (9, [(key, current)]), (11, [(key, finished)])]))
            .write(to: folder.appendingPathComponent("000007.log"))
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chats["cursor:bc-harbor-1"]?.status == .ready && chats["cursor:bc-harbor-1"]?.reviewedBySource == nil
                     && chats["cursor:tide-1"] == nil, "A newly saved roster should replace the one read before")

        // Signed out, Cursor clears the saved roster; deleting the key does the same.
        try! Data(fixtureLevelLog([(13, [(key, nil)])])).write(to: folder.appendingPathComponent("000009.log"))
        precondition(LevelDBReader.value(for: key, in: folder) == nil)
        precondition(provider.scan().map(\.id) == ["cursor:bc-harbor-1", "cursor:bc-pier-1", "cursor:bc-quay-1"]
                     && provider.scan().first?.status == .ready, "Without a roster the editor's list is all there is")
    }

    /// A LevelDB log: 32 KB blocks of record fragments, each with a 7-byte header.
    static func fixtureLevelLog(_ batches: [(sequence: UInt64, writes: [(key: [UInt8], value: [UInt8]?)])]) -> [UInt8] {
        var log: [UInt8] = []
        for batch in batches {
            var record = fixtureLittleEndian(batch.sequence, count: 8) + fixtureLittleEndian(UInt64(batch.writes.count), count: 4)
            for write in batch.writes {
                record += [write.value == nil ? 0 : 1] + fixtureVarint(write.key.count) + write.key
                if let value = write.value { record += fixtureVarint(value.count) + value }
            }
            var offset = 0
            var first = true
            repeat {
                var left = 32_768 - log.count % 32_768
                if left < 7 {
                    log += [UInt8](repeating: 0, count: left)
                    left = 32_768
                }
                let count = min(record.count - offset, left - 7)
                let last = offset + count == record.count
                let kind: UInt8 = first ? (last ? 1 : 2) : (last ? 4 : 3)
                log += [0, 0, 0, 0] + fixtureLittleEndian(UInt64(count), count: 2) + [kind] + record[offset..<offset + count]
                offset += count
                first = false
            } while offset < record.count
        }
        return log
    }

    /// A LevelDB table with one Snappy-compressed data block, an index and a footer.
    private static func fixtureLevelTable(_ entries: [(key: [UInt8], sequence: UInt64, value: [UInt8])]) -> [UInt8] {
        func block(_ entries: [(key: [UInt8], value: [UInt8])]) -> [UInt8] {
            var block: [UInt8] = []
            for entry in entries {
                block += fixtureVarint(0) + fixtureVarint(entry.key.count) + fixtureVarint(entry.value.count) + entry.key + entry.value
            }
            return block + fixtureLittleEndian(0, count: 4) + fixtureLittleEndian(1, count: 4)
        }
        // Snappy made of literal runs only: valid, and enough to take the reader through unpacking.
        func packed(_ bytes: [UInt8]) -> [UInt8] {
            var packed = fixtureVarint(bytes.count)
            var offset = 0
            while offset < bytes.count {
                let count = min(60, bytes.count - offset)
                packed += [UInt8((count - 1) << 2)] + bytes[offset..<offset + count]
                offset += count
            }
            return packed
        }
        let sorted = entries.map { (key: $0.key + fixtureLittleEndian($0.sequence << 8 | 1, count: 8), value: $0.value) }
            .sorted { $0.key.dropLast(8).lexicographicallyPrecedes($1.key.dropLast(8)) }
        var table: [UInt8] = []
        let data = packed(block(sorted))
        table += data + [1, 0, 0, 0, 0]
        let meta = block([])
        let metaOffset = table.count
        table += meta + [0, 0, 0, 0, 0]
        let index = block([(sorted.last!.key, fixtureVarint(0) + fixtureVarint(data.count))])
        let indexOffset = table.count
        table += index + [0, 0, 0, 0, 0]
        var footer = fixtureVarint(metaOffset) + fixtureVarint(meta.count) + fixtureVarint(indexOffset) + fixtureVarint(index.count)
        footer += [UInt8](repeating: 0, count: 40 - footer.count)
        return table + footer + [0x57, 0xfb, 0x80, 0x8b, 0x24, 0x75, 0x47, 0xdb]
    }

    /// Simulate a process that exits before Side Eye can read a single desktop summary.
    /// Exercise actual filesystem notifications with a controlled owner instead of a real agent.
    private static func checkAntigravityLaunchEvents() {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-launch-" + UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let cli = home.appendingPathComponent(AntigravityLaunches.folder)
        let presence = cli.appendingPathComponent("presence")
        try! files.createDirectory(at: presence, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let lock = presence.appendingPathComponent(id + ".lock")
        let journal = cli.appendingPathComponent("conversation_summaries.db-wal")
        try! Data().write(to: journal)
        let running = home.appendingPathComponent("running")
        for signal in [lock, journal] {
            let captured = DispatchSemaphore(value: 0)
            let start = Date().timeIntervalSince1970 - 1
            let monitor = AntigravityLaunchMonitor(home: home) { _ in
                guard FileManager.default.fileExists(atPath: running.path) else { return [:] }
                captured.signal()
                return [id: .agent(startedAt: start)]
            }
            monitor.setEnabled(true)
            try! Data().write(to: running)
            try! Data([1]).write(to: signal)
            precondition(captured.wait(timeout: .now() + 5) == .success, "A new lock or a reused chat's journal should wake the monitor")
            try! files.removeItem(at: running)
            let result = monitor.snapshot()
            precondition(result.live.isEmpty && result.recent[id] != nil, "An exited owner is evidence, never a live session")
            let observed = result.recent[id]!.observedAt
            func matched(_ asked: Double, cli: Bool = true) -> Bool {
                var summary = AntigravityStore.Summary()
                summary.isNoninteractiveCLI = cli
                summary.askedAt = asked
                let chat = AntigravityStore.Chat(id: id, summary: summary)
                return AntigravityLaunches.agentTurns(in: [chat], owners: result.live,
                    recent: result.recent, previous: [:])[id] == asked
            }
            precondition(matched(start + 0.5) && !matched(start - 1) && !matched(observed + 0.01) && !matched(start + 0.5, cli: false),
                         "Only a CLI prompt within the observed process lifetime should be quiet")
            monitor.setEnabled(false)
            precondition(monitor.snapshot().recent.isEmpty, "Turning Antigravity off should discard pending observations")
        }
    }

    /// Antigravity's list of chats and the steps of each, as its own files hold them.
    private static func checkAntigravity(now: Date) {
        func part(_ number: Int, _ bytes: [UInt8]) -> [UInt8] { fixtureVarint(number << 3 | 2) + fixtureVarint(bytes.count) + bytes }
        func part(_ number: Int, _ text: String) -> [UInt8] { part(number, Array(text.utf8)) }
        func flag(_ number: Int, _ value: Int) -> [UInt8] { fixtureVarint(number << 3) + fixtureVarint(value) }
        func time(_ seconds: Double) -> [UInt8] {
            flag(1, Int(seconds)) + flag(2, Int((seconds - seconds.rounded(.down)) * 1_000_000_000))
        }
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        let clock = now.timeIntervalSince1970.rounded(.down)
        // A chat that changed `age` seconds ago, was last written to by you `asked` seconds ago and was
        // last open `viewed` seconds ago. `run` is Antigravity's run status: 1 idle, 2 running.
        func summary(_ title: String, age: Double, asked: Double? = nil, viewed: Double? = nil, run: Int = 1,
                     notes: [UInt8] = [], facts: [UInt8] = [], more: [UInt8] = []) -> [UInt8] {
            part(1, title) + part(3, time(clock - age)) + flag(5, run) + part(10, time(clock - (asked ?? age + 60)))
                + part(15, part(1, title) + (viewed.map { part(7, time(clock - $0)) } ?? []) + notes)
                + part(17, part(6, "root") + facts) + flag(22, 4) + more
        }
        func asks(_ question: String) -> [UInt8] { flag(1, 138) + flag(4, 9) + part(154, part(1, part(1, question))) }
        let cli = flag(20, 17)
        let noninteractive = flag(25, 2)
        let ids = (1...17).map { String(format: "0a6f1c2e-0000-4000-8000-%012d", $0) }
        let parent = ids[0]
        let rows: [(id: String, summary: [UInt8])] = [
            (ids[0], summary("Tide table export", age: 600, viewed: 300, facts: part(7, "file:///Users/sample/lighthouse"))),
            // You renamed this one, and have not had it open since it finished.
            (ids[1], part(1, "Count the lanterns in the store room") + part(3, time(clock - 500)) + flag(5, 1)
                + part(10, time(clock - 560)) + part(15, part(1, "Lantern inventory") + part(7, time(clock - 900)))),
            (ids[2], summary("Buoy repaint plan", age: 20, run: 2, facts: noninteractive, more: cli)),
            // The agent itself is idle while the subagents it started still work.
            (ids[3], summary("Slipway survey", age: 30, facts: flag(25, 1), more: cli + flag(21, 1) + flag(30, 1))),
            (ids[4], summary("Ferry timetable", age: 40, run: 2,
                             more: part(8, part(1, asks("Which season should the timetable cover?")) + flag(2, 6)))),
            (ids[5], summary("Mooring fees", age: 50, run: 2, facts: noninteractive,
                             more: cli + part(8, part(1, flag(1, 21) + flag(4, 9)) + flag(2, 3)))),
            // Stopped before the agent said anything.
            (ids[6], summary("Net repair notes", age: 70, asked: 70)),
            (ids[7], summary("Old harbour map", age: 80, notes: flag(4, 1))),
            (ids[8], summary("Survey helper", age: 90, run: 2, facts: part(5, parent) + part(8, part(1, "helper")))),
            (ids[9], summary("Quick aside", age: 100, more: flag(22, 22))),
            (ids[10], summary("Morning suggestion", age: 110, notes: part(3, "proactive"))),
            (ids[11], summary("Winter storage", age: 3 * 86_400)),
            (ids[12], summary("Stopped run", age: 120, run: 2, more: flag(23, 1))),
            (ids[13], summary("Chart upload", age: 130, viewed: 10, more: flag(28, 1))),
            (ids[14], summary("Suggestion taken up", age: 140, notes: part(3, "proactive") + part(3, "proactive_acted"))),
            (ids[15], summary("Marked for later", age: 150, viewed: 10, notes: flag(8, 1))),
            ("not-a-chat", summary("Stray row", age: 10)),
            (ids[16], [0xff, 0xff, 0xff]),
        ]

        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent("side-eye-antigravity-" + UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: home) }
        let root = home.appendingPathComponent(AntigravityStore.folder, isDirectory: true)
        try! files.createDirectory(at: root.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        try! files.createDirectory(at: root.appendingPathComponent("daemon"), withIntermediateDirectories: true)
        let list = root.appendingPathComponent("conversation_summaries.db")
        func writeList(_ rows: [(id: String, summary: [UInt8])]) {
            try? files.removeItem(at: list)
            let values = rows.enumerated().map { "('\($0.element.id)', '\(String(format: "%06d", $0.offset))', X'\(hex($0.element.summary))')" }
            createFixtureDatabase(at: list, sql: """
                CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, last_modified_time TEXT, raw_summary BLOB);
                INSERT INTO conversation_summaries VALUES \(values.joined(separator: ", "));
                """)
        }
        writeList(rows)
        // The steps of a chat: your message is step 14, the agent's reply 15, a tool 132, a question 138.
        func writeSteps(_ id: String, _ steps: [(type: Int, status: Int, body: [UInt8])]) {
            let values = steps.enumerated().map { index, step in
                "(\(index), \(step.type), \(step.status), X'\(hex(flag(1, step.type) + flag(4, step.status) + step.body))')"
            }
            createFixtureDatabase(at: root.appendingPathComponent("conversations/\(id).db"), sql: """
                CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_payload BLOB);
                INSERT INTO steps VALUES \(values.joined(separator: ", "));
                """)
        }
        func you(_ text: String) -> [UInt8] { part(19, part(2, text) + part(3, part(1, text))) }
        func agent(_ text: String?) -> [UInt8] { part(20, part(3, "thinking it over") + (text.map { part(1, $0) } ?? [])) }
        writeSteps(ids[0], [
            (14, 3, you("List the harbour lights.")), (15, 3, agent("There are four harbour lights.")),
            (14, 3, you("Export the tide table as CSV.")), (15, 3, agent(nil)), (132, 3, part(140, "tool output")),
            (15, 3, agent("I read the tide table.")), (15, 5, agent("A reply that was taken back.")),
            (15, 3, agent("The export is in tides.csv with 365 rows.")),
        ])
        writeSteps(ids[2], [(14, 3, part(19, part(3, part(1, "Plan the")) + part(3, part(1, "buoy repaint.")))),
                            (15, 3, agent("Checking which buoys need paint."))])
        writeSteps(ids[4], [(14, 3, you("Draft the ferry timetable.")), (138, 9, part(154, part(1, part(1, "Which season should the timetable cover?"))))])

        let suite = "side-eye-antigravity-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: Source.cursor.enabledKey)
        defaults.set(false, forKey: Source.grok.enabledKey)
        final class Launches: @unchecked Sendable {
            var owners: AntigravityLaunches.Owners = [:]
        }
        let launches = Launches()
        let provider = DesktopProvider(home: home, defaults: defaults, antigravityOwners: { _ in launches.owners })
        let note = root.appendingPathComponent("daemon/hub_1.json")
        try! Data(#"{"pid":\#(ProcessInfo.processInfo.processIdentifier),"httpPort":1}"#.utf8).write(to: note)
        var chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        func chat(_ index: Int) -> Session? { chats["antigravity:" + ids[index]] }
        precondition(Set(chats.keys) == Set([0, 1, 2, 3, 4, 5, 6, 12, 13, 14, 15].map { "antigravity:" + ids[$0] }),
                     "Archived chats, subagents, side questions, untouched suggestions, old chats and unreadable rows stay out, got \(chats.keys.sorted())")
        let export = chat(0)!
        precondition(export.source == .antigravity && export.title == "Tide table export" && export.detail == "lighthouse"
                     && export.status == .ready && export.reviewedBySource == true
                     && export.updatedAt == Date(timeIntervalSince1970: clock - 600) && export.completedAt == export.updatedAt
                     && export.route == .antigravity(chat: ids[0]),
                     "A finished chat you had open since is ready and read, got \(export)")
        precondition(chat(1)!.title == "Lantern inventory" && chat(1)!.status == .ready && chat(1)!.reviewedBySource == nil,
                     "The name you gave a chat wins, and a reply you have not opened is unread")
        precondition(chat(15)!.status == .ready && chat(15)!.reviewedBySource == nil, "A chat you marked unread is unread")
        precondition(chat(2)!.status == .working && chat(3)!.status == .working,
                     "A running agent, and one waiting on its subagents, are working")
        precondition(chat(2)!.isAgentLaunched == false && chat(5)!.isAgentLaunched == false,
                     "CLI mode alone should never mute a completion")
        for path in ["/bin/claude", "/test/.local/share/claude/versions/2.1.0", "/test/Contents/Resources/codex"] {
            precondition(AntigravityLaunches.isAgent(path))
        }
        for path in ["/test/Contents/MacOS/Claude", "/test/Contents/MacOS/Codex", "/bin/zsh", "/bin/node"] {
            precondition(!AntigravityLaunches.isAgent(path), "A desktop app or generic launcher is not an agent")
        }
        let agent = AntigravityLaunches.Owner.agent(startedAt: clock - 120)
        launches.owners = [ids[2]: agent, ids[3]: agent, ids[5]: .unverified]
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chat(2)!.isAgentLaunched == true && chat(3)!.isAgentLaunched == false
                     && chat(5)!.isAgentLaunched == false,
                     "With no database changes, only the matching noninteractive agent run should be quiet")
        launches.owners = [ids[2]: .unverified, ids[5]: agent]
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chat(2)!.isAgentLaunched == false && chat(5)!.isAgentLaunched == true,
                     "An unverified owner should clear a previous match, and approvals should still be detected")
        launches.owners = [ids[2]: .agent(startedAt: clock - 1)]
        precondition(provider.scan().first { $0.id == chat(2)!.id }?.isAgentLaunched == false,
                     "A new process cannot have sent a prompt that predates it")
        launches.owners = [ids[2]: agent]
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        launches.owners = [:]
        let nextProvider = DesktopProvider(home: home, defaults: defaults, antigravityOwners: { _ in [:] })
        let historical = nextProvider.history().first { $0.id == chat(2)!.id }
        precondition(historical?.isAgentLaunched == true && historical?.status == .idle,
                     "History should keep launch metadata without treating the chat as running")
        for bytes in [cli, part(17, noninteractive), flag(20, 1) + part(17, noninteractive), cli + part(17, flag(25, 99))] {
            precondition(!AntigravityStore.summary(bytes).isNoninteractiveCLI,
                         "Only a known CLI source and explicit noninteractive mode together identify a background run")
        }
        precondition(chat(4)!.status == .needsInput && chat(5)!.status == .needsInput, "A step that waits for you needs you")
        precondition(chat(6)!.status == .idle && chat(12)!.status == .idle,
                     "A chat stopped before any reply, and one you ended, are idle")

        let reader = SessionEvidenceReader(home: home)
        var evidence = reader.read(export, includeTranscript: true)
        precondition(evidence.latestRequest == "Export the tide table as CSV."
                     && evidence.latestOutcome == "I read the tide table.\n\nThe export is in tides.csv with 365 rows."
                     && evidence.pendingAction == nil && evidence.activityContext == nil,
                     "A finished chat gives your newest message and what the agent said since, got \(evidence)")
        evidence = reader.read(export, includeTranscript: false)
        precondition(evidence.latestRequest == nil && evidence.latestOutcome == nil, "With previews off no message is read")
        evidence = reader.read(chat(2)!, includeTranscript: true)
        precondition(evidence.latestRequest == "Plan the buoy repaint." && evidence.latestOutcome == nil
                     && evidence.activityContext == "Antigravity’s latest progress message: Checking which buoys need paint.",
                     "A running chat gives your message and the agent's newest note, got \(evidence)")
        evidence = reader.read(chat(4)!, includeTranscript: true)
        precondition(evidence.pendingAction == "Which season should the timetable cover?"
                     && evidence.latestRequest == "Draft the ferry timetable." && evidence.activityContext == nil,
                     "A question the agent waits on is what you have to do, got \(evidence)")
        evidence = reader.read(chat(5)!, includeTranscript: true)
        precondition(evidence.pendingAction == nil && evidence.latestRequest == nil
                     && evidence.activityContext == "Antigravity is waiting for you to approve a step or answer it.",
                     "A step that waits without a question says so, got \(evidence)")
        precondition(reader.read(chat(13)!, includeTranscript: true).activityContext == "Antigravity reports that the latest run stopped on an error.")
        precondition(AntigravityStore.latestTurn(of: "../" + ids[0], home: home) == nil
                     && AntigravityStore.summary(of: "not-a-chat", home: home) == nil, "Only a chat's own name opens a file")

        // A terminal process can keep working even if the desktop app has quit.
        try! Data(#"{"pid":2147483646}"#.utf8).write(to: note)
        launches.owners = [ids[2]: .unverified]
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chat(2)!.status == .working && chat(2)!.isAgentLaunched == false,
                     "A manual CLI run should not announce completion while it is still running")
        launches.owners = [ids[2]: agent]
        precondition(provider.scan().first { $0.id == chat(2)!.id }?.isAgentLaunched == true)
        launches.owners = [:]
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chat(2)!.status == .ready && chat(3)!.status == .ready && chat(4)!.status == .needsInput,
                     "With Antigravity closed a chat left marked as running is not working")

        writeList([(ids[2], summary("Buoy repaint plan", age: 8, asked: 80, facts: noninteractive, more: cli))])
        let completed = nextProvider.scan().first!
        precondition(completed.isAgentLaunched == true && completed.status == .ready,
                     "The same turn should stay quiet after the process exits, the reply changes and Side Eye restarts")
        writeList([(ids[2], summary("Buoy repaint plan", age: 6, asked: 7, facts: noninteractive, more: cli))])
        precondition(nextProvider.scan().first?.isAgentLaunched == false,
                     "The next prompt in the same CLI chat must earn its own match")

        // The list changes on disk: the next scan reads it again.
        writeList([(ids[2], summary("Buoy repaint plan", age: 5, viewed: 1))])
        chats = Dictionary(uniqueKeysWithValues: provider.scan().map { ($0.id, $0) })
        precondition(chats.count == 1 && chat(2)!.status == .ready && chat(2)!.reviewedBySource == true,
                     "A changed list should be read again, got \(chats.values.map(\.status))")
        try! files.removeItem(at: list)
        precondition(provider.scan().isEmpty, "Without Antigravity's list there are no chats")
        defaults.set(false, forKey: Source.antigravity.enabledKey)
        writeList(rows)
        precondition(provider.scan().isEmpty, "Antigravity switched off in Settings is not read")

        // A row in Antigravity's sidebar is a link that ends in its chat's name.
        func link(_ path: String) -> URL { URL(string: "http://127.0.0.1:61000" + path)! }
        precondition(AntigravityJump.chat(of: link("/c/" + ids[0])) == ids[0]
                     && AntigravityJump.chat(of: link("/c/" + ids[0].uppercased())) == ids[0]
                     && AntigravityJump.chat(of: link("/battle/" + ids[0])) == nil
                     && AntigravityJump.chat(of: link("/c/not-a-chat")) == nil
                     && AntigravityJump.chat(of: link("/customizations/installed")) == nil,
                     "Only a link to a chat names one")

        // Opening the exact chat takes a macOS permission. It is offered only with Antigravity on, and
        // nothing is requested until someone presses Allow.
        final class Access: @unchecked Sendable {
            var allowed = false
            var requests = 0
        }
        let access = Access()
        let settings = PreferencesModel(store: SessionStore(defaults: nil), defaults: defaults)
        settings.accessibilityAllowed = { access.allowed }
        settings.askForAccessibility = { access.requests += 1 }
        settings.refreshSystemState()
        precondition(!settings.offersAntigravityChats, "With Antigravity off nobody is asked about the permission")
        settings.setSource(.antigravity, enabled: true)
        precondition(settings.offersAntigravityChats == Source.antigravity.hasLocalData,
                     "The permission is offered where Antigravity is on this Mac and switched on")
        precondition(access.requests == 0 && !settings.canOpenAntigravityChat, "Showing the offer requests nothing")
        // macOS can stop honouring a permission it once gave, so every press asks again.
        settings.allowAntigravityChats()
        settings.allowAntigravityChats()
        precondition(access.requests == 2 && !settings.canOpenAntigravityChat,
                     "Each press asks macOS again, got \(access.requests)")
        access.allowed = true
        settings.allowAntigravityChats()
        precondition(settings.canOpenAntigravityChat, "Once macOS allows it, Settings says so")
    }

    static func fixtureVarint(_ value: Int) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        while value >= 0x80 {
            bytes.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        return bytes + [UInt8(value)]
    }

    private static func fixtureLittleEndian(_ value: UInt64, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    static func createFixtureDatabase(at url: URL, sql: String) {
        var database: OpaquePointer?
        let result = sqlite3_open(url.path, &database)
        defer { sqlite3_close(database) }
        precondition(result == SQLITE_OK && database != nil, "Could not create SQLite fixture")
        let executed = sqlite3_exec(database, sql, nil, nil, nil)
        precondition(executed == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }

    private static func checkRailPlacement() {
        let visible = CGRect(x: 100, y: 30, width: 1_440, height: 1_000)
        let size = CGSize(width: 18, height: 60)
        let inset = RailPlacement.screenInset
        let defaultRail = RailPlacement.railFrame(in: visible, size: size, fraction: nil)
        precondition(defaultRail.maxX == visible.maxX - 3 && defaultRail.maxY == visible.maxY - 190)
        let shorter = CGRect(x: 100, y: 30, width: 1_440, height: 420)
        precondition(RailPlacement.railFrame(in: shorter, size: size, fraction: nil).maxY == shorter.maxY - 84)

        let bottomRail = RailPlacement.railFrame(in: visible, size: size, fraction: 0)
        let topRail = RailPlacement.railFrame(in: visible, size: size, fraction: 1)
        precondition(bottomRail.minY == visible.minY + inset && topRail.maxY == visible.maxY - inset)
        precondition(RailPlacement.fraction(forCenterY: visible.minY - 20, in: visible, size: size) == 0)
        precondition(RailPlacement.fraction(forCenterY: visible.maxY + 20, in: visible, size: size) == 1)
        precondition(RailPlacement.railFrame(in: visible, size: size, fraction: -.infinity) == defaultRail)
        precondition(RailPlacement.railFrame(in: visible, size: size, fraction: .nan) == defaultRail)
        precondition(RailPlacement.railFrame(in: visible, size: size, fraction: -0.2) == bottomRail)
        precondition(RailPlacement.railFrame(in: visible, size: size, fraction: 1.2) == topRail)

        let secondary = CGRect(x: -1_512, y: -530, width: 1_512, height: 840)
        let secondaryRail = RailPlacement.railFrame(in: secondary, size: size, fraction: 0.32)
        let saved = RailPlacement.fraction(forCenterY: secondaryRail.midY, in: secondary, size: size)
        precondition(abs(saved - 0.32) < 0.0001 && secondaryRail.maxX == secondary.maxX - 3)
        let resized = CGRect(x: -1_920, y: -720, width: 1_920, height: 1_080)
        let resizedRail = RailPlacement.railFrame(in: resized, size: size, fraction: saved)
        precondition(abs(RailPlacement.fraction(forCenterY: resizedRail.midY, in: resized, size: size) - saved) < 0.0001)
        precondition(resizedRail.midY != secondaryRail.midY)

        let tiny = CGRect(x: 0, y: -70, width: 300, height: 70)
        let tinyRail = RailPlacement.railFrame(in: tiny, size: size, fraction: 0)
        precondition(tinyRail.midY == tiny.midY && tinyRail.minY >= tiny.minY)
        precondition(RailPlacement.fraction(forCenterY: tinyRail.midY, in: tiny, size: size) == 0.5)

        let height: CGFloat = 430
        precondition(RailPlacement.panelTop(for: height, near: defaultRail.maxY, in: visible) == defaultRail.maxY)
        let raisedTop = RailPlacement.panelTop(for: height, near: bottomRail.maxY, in: visible)
        precondition(raisedTop - height == visible.minY + inset, "A panel near the lower rail must fit on-screen")
        precondition(RailPlacement.panelTop(for: 46, near: bottomRail.maxY, in: visible) == bottomRail.maxY)
        precondition(RailPlacement.panelTop(for: height, near: visible.maxY + 20, in: visible) == visible.maxY - inset)
        precondition(RailPlacement.panelTop(for: visible.height, near: bottomRail.maxY, in: visible) == visible.maxY)
    }

    private static func checkCompletionNudges(now: Date) {
        let suite = "side-eye.completion-nudges.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }
        let store = SessionStore(defaults: defaults)
        var nudged: [String] = []
        store.onAttention = { nudged += $0.map(\.id) }
        func chats(_ status: SessionStatus) -> [Session] {
            var delegated = sample("delegated", .antigravity, "Review", status, now)
            delegated.isAgentLaunched = true
            var interactive = sample("interactive", .antigravity, "Review", status, now)
            interactive.isAgentLaunched = false
            var manual = sample("manual", .antigravity, "Review", status, now)
            manual.isAgentLaunched = false
            return [delegated, interactive, manual, sample("unknown", .antigravity, "Review", status, now),
                    sample("other", .claude, "Review", status, now)]
        }
        let finished = chats(.ready)
        store.ingest(chats(.working), now: now)
        store.ingest(finished, now: now)
        precondition(nudged.sorted() == ["interactive", "manual", "other", "unknown"] && !store.isAttentionPending(for: finished[0]),
                     "Only a confirmed agent-launched Antigravity completion should be quiet by default")
        precondition(store.attentionCount == 5 && store.shownRows.count == 5 && store.shownRows.allSatisfy(\.needsReview),
                     "Quiet completions should stay visible, unread and counted")
        precondition(store.isAttentionPending(for: chats(.needsInput)[0]),
                     "A background run waiting for approval should still nudge")

        nudged.removeAll()
        store.setNotifyOnCompletion(true, for: finished[0])
        store.setNotifyOnCompletion(false, for: finished[1])
        store.ingest(finished, now: now)
        precondition(nudged.isEmpty && !store.isAttentionPending(for: finished[1]),
                     "Changing a preference should drop a muted nudge without replaying an old completion")
        let reloaded = SessionStore(defaults: defaults)
        reloaded.onAttention = { nudged += $0.map(\.id) }
        reloaded.ingest(finished, now: now)
        precondition(nudged.isEmpty && reloaded.notifiesOnCompletion(finished[0]) && !reloaded.notifiesOnCompletion(finished[1]))
        reloaded.ingest(chats(.needsInput), now: now)
        precondition(nudged.sorted() == ["delegated", "interactive", "manual", "other", "unknown"],
                     "Completion preferences must leave input requests alone")
        nudged.removeAll()
        reloaded.ingest(finished, now: now)
        precondition(nudged.sorted() == ["delegated", "manual", "other", "unknown"],
                     "Completion overrides follow the chat ID across relaunches, even for chats with the same title")
    }

    private static func checkAttentionFilters(now: Date) {
        let store = SessionStore(defaults: nil)
        let newest = sample("newest", .codex, "Export retry", .ready, now.addingTimeInterval(-120),
                            completedAt: now.addingTimeInterval(-120), stateSummary: "Rerun the staging checks.")
        let older = sample("older", .cursor, "Export layout", .ready, now.addingTimeInterval(-180),
                           completedAt: now.addingTimeInterval(-600), stateSummary: "Check the staging layout.")
        let blocked = sample("blocked", .claude, "Export approval", .needsInput, now)
        let working = sample("working", .grok, "Export tests", .working, now, stateSummary: "Running staging tests.")
        let quiet = sample("quiet", .grok, "Export notes", .idle, now)
        var read = sample("read", .codex, "Reviewed export", .ready, now, completedAt: now)
        read.reviewedBySource = true
        let fixtures = [newest, older, blocked, working, quiet, read]
        store.ingest(fixtures, now: now)
        store.markUnread(working)
        store.markUnread(quiet)
        precondition(store.filter == .all && store.count(for: .all) == fixtures.count)
        precondition(store.count(for: .needsInput) == 1 && store.count(for: .toReview) == 2)
        precondition(!store.showsAllSummaries, "A new sidebar should default to Compact")

        var changes = 0
        store.onRowsChanged = { changes += 1 }
        store.setFilter(.toReview)
        precondition(changes == 1 && store.selectedID == newest.id)
        precondition(store.shownRows.map(\.id) == [newest.id, older.id], "Review filter must preserve completion order")
        precondition(store.session(in: 2)?.id == older.id && store.session(in: 3) == nil)
        precondition(store.nextAttention()?.id == blocked.id, "The visible filter must leave the global attention queue intact")
        store.setFilter(.toReview)
        precondition(changes == 1)

        store.setQuery("staging")
        store.numberEntry = ""
        store.appendJumpDigit("2")
        for expanded in [true, false] {
            store.setShowsAllSummaries(expanded)
            precondition(store.showsAllSummaries == expanded)
            precondition(store.filter == .toReview && store.query == "staging")
            precondition(store.shownRows.map(\.id) == [newest.id, older.id],
                         "Both layouts must search summaries within the same filtered rows")
            precondition(store.session(in: 1)?.id == newest.id && store.session(in: 2)?.id == older.id)
            precondition(store.numberEntry == "2" && store.enteredSession?.id == older.id && store.selectedID == older.id,
                         "Switching summary layouts must preserve the entered row")
        }
        store.numberEntry = nil
        store.setQuery("cursor export")
        precondition(store.shownRows.map(\.id) == [older.id] && store.selectedID == older.id)
        precondition(store.session(in: 1)?.id == older.id && store.count(for: .toReview) == 2)
        store.setFilter(.needsInput)
        precondition(store.shownRows.isEmpty && store.selectedID == nil && store.count(for: .needsInput) == 1)
        store.setQuery("")
        precondition(store.shownRows.map(\.id) == [blocked.id] && store.selectedID == blocked.id)
        store.acknowledge(blocked)
        precondition(store.shownRows.map(\.id) == [blocked.id] && store.count(for: .needsInput) == 1,
                     "Opening a chat must leave its pending input in the filter")
        precondition(!store.shownRows[0].needsReview)

        store.setFilter(.toReview)
        store.markRead(newest)
        precondition(store.shownRows.map(\.id) == [older.id] && store.count(for: .toReview) == 1)
        store.markUnread(newest)
        precondition(store.shownRows.map(\.id) == [newest.id, older.id])
        store.hide(older)
        precondition(store.count(for: .toReview) == 1)
        precondition(store.undoHide() && store.session(in: 2)?.id == older.id)
        store.acknowledge(older)
        precondition(store.shownRows.map(\.id) == [newest.id])

        let secondRequest = sample("blocked-2", .claude, "More export approval", .needsInput, now)
        var alerts: [String] = []
        store.onAttention = { alerts += $0.map(\.id) }
        store.ingest(fixtures + [secondRequest], now: now)
        precondition(alerts == [secondRequest.id] && store.shownRows.map(\.id) == [newest.id],
                     "The visible filter must leave alerts for another scope enabled")

        let busy = SessionStore(defaults: nil)
        let reviews = (1...13).map { position in
            let completion = now.addingTimeInterval(-Double(position))
            return sample("result-\(position)", .codex, "Review result \(position)", .ready, completion,
                          completedAt: completion)
        }
        busy.ingest(reviews + [blocked], now: now)
        busy.setFilter(.toReview)
        busy.numberEntry = ""
        busy.appendJumpDigit("1")
        busy.appendJumpDigit("2")
        precondition(busy.enteredSession?.id == "result-12" && busy.selectedID == "result-12")
        let justFinished = sample("finished", .cursor, "Just finished", .ready, now, completedAt: now)
        busy.ingest(reviews + [blocked, justFinished], now: now)
        precondition(busy.numberEntry == "12" && busy.enteredSession?.id == "result-11" && busy.selectedID == "result-11",
                     "A live reorder must keep number entry and row selection aligned")
        busy.hide(reviews[0])
        precondition(busy.enteredSession?.id == "result-12" && busy.selectedID == "result-12",
                     "An archive must not move selection away from the entered number")
        busy.setFilter(.all)
        precondition(busy.numberEntry == "" && busy.enteredSession == nil)
        busy.appendJumpDigit("1")
        busy.appendJumpDigit("2")
        busy.setQuery("review result 13")
        precondition(busy.numberEntry == "" && busy.selectedID == "result-13" && busy.session(in: 1)?.id == "result-13")
        busy.setFilter(.needsInput)
        precondition(busy.numberEntry == nil && busy.selectedID == nil && busy.session(in: 1) == nil)
    }

    private static func checkGrouping(now: Date) {
        let store = SessionStore(defaults: nil)
        let olderReply = sample("older-reply", .codex, "Older reply", .ready, now,
                                completedAt: now.addingTimeInterval(-900))
        let newerReply = sample("newer-reply", .cursor, "Newer reply", .ready, now,
                                completedAt: now.addingTimeInterval(-60))
        let input = sample("input", .claude, "Approve deploy", .needsInput, now.addingTimeInterval(-300))
        let slowWorking = sample("slow", .codex, "Slow turn", .working, now.addingTimeInterval(-600))
        let fastWorking = sample("fast", .claude, "Fast turn", .working, now.addingTimeInterval(-30))
        let quiet = sample("quiet", .grok, "Quiet notes", .idle, now.addingTimeInterval(-3_600))
        let fixtures = [olderReply, newerReply, input, slowWorking, fastWorking, quiet]
        store.ingest(fixtures, now: now)
        precondition(store.sections.map(\.group) == [.needsInput, .finished, .working])
        precondition(store.shownRows.map(\.id) == [input.id, newerReply.id, olderReply.id, fastWorking.id, slowWorking.id],
                     "Groups should list their rows newest first and leave idle chats out of the Inbox")
        precondition(store.sidebarItems.first == .header(.needsInput, count: 1, read: 0)
                     && SessionGroup.needsInput.label == "Needs you" && SessionGroup.finished.label == "Review")
        precondition(store.nextActionID == input.id && store.session(in: 4)?.id == fastWorking.id)

        let order = store.shownRows.map(\.id)
        store.acknowledge(newerReply)
        precondition(store.shownRows.map(\.id) == order && store.rows.first { $0.id == newerReply.id }?.needsReview == false,
                     "Reading a reply must change how it looks, not where it is")
        precondition(store.sidebarItems.contains(.header(.finished, count: 1, read: 1)) && store.readReplyCount == 1,
                     "Review should count unread replies and account for read ones separately")
        let busier = sample(slowWorking.id, .codex, slowWorking.title, .working, now.addingTimeInterval(20))
        store.ingest([olderReply, newerReply, input, busier, fastWorking, quiet], now: now)
        precondition(store.shownRows.map(\.id) == order, "New activity must not reshuffle Working")

        store.ingest([olderReply, newerReply, input, busier, fastWorking, quiet], now: now.addingTimeInterval(9 * 3_600))
        precondition(store.shownRows.map(\.id) == order,
                     "A read reply should stay under Review until it is archived, however old it gets")

        store.selectedID = newerReply.id
        precondition(store.archiveRead() == 1 && store.readReplyCount == 0
                     && store.shownRows.map(\.id) == [input.id, olderReply.id, fastWorking.id, slowWorking.id]
                     && store.selectedID == olderReply.id,
                     "Archive all read should clear read replies only and keep the selection nearby")
        precondition(store.archiveRead() == 0, "With nothing read there is nothing to archive")
        precondition(store.undoHide() && store.shownRows.map(\.id) == order, "Undo should bring every read reply back")

        store.selectedID = input.id
        precondition(store.selectGroup(forward: true) && store.selectedID == newerReply.id)
        precondition(store.selectGroup(forward: true) && store.selectedID == fastWorking.id)
        precondition(!store.selectGroup(forward: true), "⌥↓ should stop at the last group")
        precondition(store.selectGroup(forward: false) && store.selectedID == newerReply.id)

        store.setQuery("notes")
        precondition(store.shownRows.map(\.id) == [quiet.id] && store.sections.first?.group == nil,
                     "Search should find idle chats and list results flat")
        store.setQuery("turn")
        precondition(store.shownRows.map(\.id) == [fastWorking.id, slowWorking.id] && !store.groupsRows,
                     "Search results should be one flat list")
        store.setQuery(nil)

        let beforeStars = store.sidebarItems
        precondition(store.togglePin(slowWorking) == true && store.togglePin(quiet) == true && store.togglePin(input) == true)
        precondition(store.sidebarItems == beforeStars, "Starring a chat must not move anything in All")
        store.setFilter(.favorites)
        precondition(store.count(for: .favorites) == 3 && store.sections.first?.group == nil
                     && (1...3).compactMap { store.session(in: $0)?.id } == [slowWorking.id, quiet.id, input.id],
                     "The Favorites tab should list stars in the order they were added")
        store.ingest([olderReply, newerReply, sample(input.id, .claude, input.title, .ready, now.addingTimeInterval(30)),
                      busier, fastWorking, quiet], now: now.addingTimeInterval(9 * 3_600))
        precondition((1...3).compactMap { store.session(in: $0)?.id } == [slowWorking.id, quiet.id, input.id],
                     "A favorite's number should hold when its status changes")
        store.ingest([olderReply, newerReply, input, busier, fastWorking, quiet], now: now.addingTimeInterval(9 * 3_600))
        store.setFilter(.all)
        store.hide(slowWorking)
        store.ingest([olderReply, newerReply, input, fastWorking], now: now.addingTimeInterval(9 * 3_600))
        store.ingest([olderReply, newerReply, input, fastWorking], now: now.addingTimeInterval(9 * 3_600))
        store.setFilter(.favorites)
        precondition((1...3).compactMap { store.session(in: $0)?.id } == [slowWorking.id, quiet.id, input.id]
                     && store.session(in: 1)?.route == slowWorking.route
                     && store.session(id: quiet.id)?.route == quiet.route,
                     "Favorites should keep archived chats and chats their app stopped reporting")
        store.markUnread(quiet)
        precondition(store.shownRows.first { $0.id == quiet.id }?.needsReview == true,
                     "Marking an aged-out favorite unread should update Favorites")
        store.markRead(quiet)
        precondition(store.shownRows.first { $0.id == quiet.id }?.needsReview == false)
        store.openPalette()
        store.typeInPalette(quiet.title)
        precondition(store.paletteEntries.contains { $0.action == .chat(quiet.id) },
                     "⌘K should still find a favorite after its app stopped reporting it")
        store.closePalette()
        store.setFilter(.all)
        precondition(!store.shownRows.contains { $0.id == slowWorking.id }, "Archiving still clears it from the Inbox")
        precondition(store.restoreArchived(slowWorking))
        precondition(store.togglePin(quiet) == false && !store.isPinned(quiet.id))

        let full = SessionStore(defaults: nil)
        let chats = (1...(SessionStore.maxPins + 1)).map {
            sample("favorite-\($0)", .codex, "Chat \($0)", .ready, now.addingTimeInterval(-Double($0)))
        }
        full.ingest(chats, now: now)
        precondition(chats.prefix(SessionStore.maxPins).allSatisfy { full.togglePin($0) == true }
                     && full.togglePin(chats[SessionStore.maxPins]) == nil,
                     "Favorites should stop at \(SessionStore.maxPins)")
        store.togglePin(slowWorking)
        store.togglePin(input)

        store.hide(input)
        store.acknowledge(olderReply)
        precondition(store.sidebarItems.first == .allClear && store.nextActionID == nil,
                     "With nothing to act on, the list should say so first")
    }

    private static func checkCockpit(now: Date) {
        func chat(_ id: String, _ source: Source, _ detail: String, _ status: SessionStatus,
                  ago: TimeInterval, unread: Bool = true) -> SessionRow {
            let session = Session(id: id, source: source, title: id, detail: detail, status: status,
                                  updatedAt: now.addingTimeInterval(-ago), route: .url("https://example.com"),
                                  completedAt: status == .ready ? now.addingTimeInterval(-ago) : nil)
            return SessionRow(session: session, needsReview: status == .ready && unread)
        }
        precondition(chat("a", .claude, "Terminal  ·  side-eye", .idle, ago: 0).session.workspace == "side-eye")
        precondition(chat("b", .claude, "Desktop", .idle, ago: 0).session.workspace == nil)
        precondition(chat("c", .codex, "rocky", .idle, ago: 0).session.workspace == "rocky")
        precondition(chat("d", .cursor, "Cloud agent", .idle, ago: 0).session.workspace == nil)

        let rows = [
            chat("quiet-eye", .codex, "side-eye", .idle, ago: 60),
            chat("working-rocky", .claude, "Terminal  ·  rocky", .working, ago: 5),
            chat("asks-eye", .claude, "Desktop  ·  Side-Eye", .needsInput, ago: 900),
            chat("read-rocky", .codex, "rocky", .ready, ago: 30, unread: false),
            chat("cursor", .cursor, "", .ready, ago: 1),
            chat("review-rocky", .antigravity, "rocky", .ready, ago: 600),
        ]
        let repos = CockpitModel.sections(rows, grouping: .project, query: nil)
        // Before any project is known, folders stand as projects. They fold case together, the one that needs you leads, and a chat without a folder groups by app.
        precondition(repos.map { $0.title.lowercased() } == ["side-eye", "rocky", "cursor"], "\(repos.map(\.title))")
        precondition(repos[0].rows.map(\.id) == ["asks-eye", "quiet-eye"] && repos[0].lead == .needsInput)
        precondition(repos[1].rows.map(\.id) == ["review-rocky", "working-rocky", "read-rocky"])
        precondition(repos[1].counts == "1 to review · 1 working · 1 more", repos[1].counts)
        precondition(repos[2].isFallback)

        let statuses = CockpitModel.sections(rows, grouping: .status, query: nil)
        precondition(statuses.map(\.title) == ["Needs you", "Review", "Working", "Idle"], "\(statuses.map(\.title))")
        let apps = CockpitModel.sections(rows, grouping: .app, query: nil)
        precondition(apps.map(\.title) == ["Codex", "Claude Code", "Cursor", "Antigravity"], "\(apps.map(\.title))")
        let found = CockpitModel.sections(rows, grouping: .project, query: "ROCKY claude")
        precondition(found.flatMap(\.rows).map(\.id) == ["working-rocky"])

        let defaults = UserDefaults(suiteName: "side-eye.cockpit-self-test.\(UUID().uuidString)")
        let model = CockpitModel(defaults: defaults)
        precondition(model.grouping == .project)
        defaults?.set("repo", forKey: CockpitModel.groupingKey)
        precondition(CockpitModel(defaults: defaults).grouping == .project, "The old Repo choice should become Project")
        model.cycleGrouping()
        precondition(model.grouping == .status && CockpitModel(defaults: defaults).grouping == .status)
        model.cycleGrouping(backward: true)
        model.cycleGrouping(backward: true)
        precondition(model.grouping == .app)
        checkProjects(now: now)
        checkBriefs(now: now)
        checkZoom(now: now)
        checkBoard(now: now)
    }

    /// The board's columns follow each chat's state, and a card says each thing once.
    private static func checkBoard(now: Date) {
        let fixtures = cockpitFixtures(now: now)
        let rows = fixtures.map { SessionRow(session: $0, needsReview: $0.status == .ready && $0.id != "usage") }
        let board = BoardController.layout(rows)
        let lanes = board.lanes
        precondition(lanes.map(\.column) == BoardColumn.allCases, "Every column shows, empty or not")
        precondition(lanes.map { Set($0.rows.map(\.id)) } ==
                     [Set(["sync", "auth", "pill"]), ["billing"], ["onboarding", "graph", "usage"], ["digest", "limits"]])
        precondition(lanes.flatMap(\.rows).count == rows.count && board.projects.first?.rows.first?.id == "billing")
        precondition(BoardController.layout([]).lanes[1].rows.isEmpty)
        let rocky = board.projects.first { $0.rows.contains { $0.id == "sync" } }
        let scoped = BoardController.layout(rows, projectID: rocky?.id, query: "graph")
        precondition(scoped.selectedProject == rocky && scoped.projects == board.projects,
                     "Filtering must keep the project picker and its selected project stable")
        precondition(scoped.lanes.flatMap(\.rows).map(\.id) == ["graph"])
        precondition(BoardController.layout(rows, projectID: "missing").selectedProject == nil)
        func card(_ title: String, status: SessionStatus = .ready, summary: String? = nil,
                  brief: ChatBrief? = nil) -> BoardCardCopy {
            let session = Session(id: "card", source: .codex, title: title, status: status, updatedAt: now,
                                  route: .url("https://example.com"), stateSummary: summary)
            return BoardCardCopy(row: SessionRow(session: session, needsReview: status == .ready), brief: brief)
        }
        for filler in ["Agent has finished turn.", "The agent has finished its turn.", "Nothing new since the last turn.",
                       "Codex reports that the latest turn completed.", "Open the chat to review its latest update.",
                       "Open the chat to respond to its pending request.", "Codex is working on “Invoice rounding”."] {
            precondition(card("Invoice rounding", summary: filler).update == nil, "Card repeated a status: \(filler)")
        }
        var brief = ChatBrief(headline: "Waiting for approval of migration 0042", story: "", now: "",
                              soWhat: "", basis: "", updated: now, topic: "Invoice rounding")
        let decision = card("New chat", status: .needsInput, brief: brief)
        precondition(decision.title == "Invoice rounding" && decision.update == brief.headline)
        brief.topic = nil
        brief.headline = "Invoice rounding"
        brief.now = "The agent has finished its turn. All 12 invoice tests passed."
        precondition(card("Invoice rounding", brief: brief).update == "All 12 invoice tests passed.")
        let progress = "Claude is backfilling 90 days of mail in batches of 500."
        brief.headline = String(progress.prefix(44))
        precondition(card("Mail import", status: .working, summary: progress, brief: brief).update
                     == "Backfilling 90 days of mail in batches of 500.")
        let untitled = card("Untitled chat", summary: "Search handles archived threads")
        precondition(untitled.title == "Search handles archived threads" && untitled.update == nil)
        brief.topic = "Permission prompt"
        brief.headline = "Approve the migration"
        precondition(card("Approve the migration", status: .needsInput, brief: brief).update == brief.headline)
        brief.headline = "The agent has finished its turn."
        brief.now = "Codex reports that the latest turn completed."
        precondition(card("Permission prompt", summary: "Approval recorded", brief: brief).update == "Approval recorded")
        var current = rows.first { $0.id == "sync" }!.session
        current.stateSummary = "Verifying the imported messages."
        brief.headline = "Backfilling the first batch"
        let live = BoardCardCopy(row: SessionRow(session: current, needsReview: false), brief: brief,
                                 now: now.addingTimeInterval(CodexBriefs.workingInterval))
        precondition(live.update == current.stateSummary, "Prefer current progress over an aging working brief")

        // Keys, as the board reads them.
        typealias Press = BoardAction.Press
        func action(_ press: Press, chord: String? = nil) -> BoardAction? { BoardAction.action(for: press, chord: chord) }
        precondition(action(Press(code: 38, text: "j")) == .moveDown)
        precondition(action(Press(code: 38, text: "J", shift: true)) == .markDown)
        precondition(action(Press(code: 126, text: "", shift: true)) == .markUp)
        precondition(action(Press(code: 125, text: "", option: true)) == .columnBottom)
        precondition(action(Press(code: 44, text: "?", shift: true)) == .help, "? should open the shortcuts")
        precondition(action(Press(code: 44, text: "/")) == .filter)
        precondition(action(Press(code: 21, text: "$", shift: true)) == .toggleIdle, "⇧4 goes by key, not symbol")
        precondition(action(Press(code: 21, text: "4")) == .goIdle)
        precondition(action(Press(code: 29, text: "0")) == .allProjects)
        precondition(action(Press(code: 33, text: "[")) == .previousProject)
        precondition(action(Press(code: 30, text: "]")) == .nextProject)
        precondition(action(Press(code: 40, text: "k", command: true)) == .palette)
        precondition(action(Press(code: 8, text: "C", command: true, shift: true)) == .copyBrief)
        precondition(action(Press(code: 0, text: "a", command: true)) == .markAll)
        precondition(action(Press(code: 13, text: "w", command: true)) == nil, "⌘W should reach the menu")
        precondition(action(Press(code: 3, text: "f", command: true, control: true)) == nil, "⌃⌘F should reach the menu")
        precondition(action(Press(code: 53, text: "\u{1b}")) == .escape)
        precondition(action(Press(code: 49, text: " ")) == .peek)
        precondition(action(Press(code: 13, text: "w"), chord: "g") == .goWorking)
        precondition(action(Press(code: 34, text: "i"), chord: "g") == .goIdle)
        precondition(action(Press(code: 7, text: "x"), chord: "g") == nil)
        // Every command has a key, and no two share one: Esc alone does two things, in turn.
        for mode in [BoardMode.columns, .zoom] {
            var seen: [String: BoardAction] = [:]
            for command in BoardAction.allCases where command.isAvailable(in: mode) {
                precondition(!command.keys(in: mode).isEmpty, "\(command) needs a key")
                for keys in command.keys(in: mode) {
                    let name = keys.joined(separator: " ")
                    if let other = seen[name], !(Set([other, command]) == [.escape, .clearMarks]) {
                        preconditionFailure("\(other) and \(command) share \(name)")
                    }
                    seen[name] = command
                }
            }
        }
        // Zoom's own keys, and those it shares with the columns.
        func zoomed(_ press: Press, chord: String? = nil) -> BoardAction? {
            BoardAction.action(for: press, chord: chord, mode: .zoom)
        }
        precondition(zoomed(Press(code: 124, text: "")) == .deeper && zoomed(Press(code: 123, text: "")) == .shallower)
        precondition(action(Press(code: 124, text: "")) == .moveRight && action(Press(code: 124, text: "", shift: true)) == nil)
        precondition(zoomed(Press(code: 21, text: "4")) == .goProject && zoomed(Press(code: 45, text: "N", shift: true)) == .onlyWaiting)
        precondition(zoomed(Press(code: 18, text: "!", shift: true)) == nil, "The list has no columns to hide")
        precondition(zoomed(Press(code: 13, text: "w"), chord: "g") == .goWorking, "G W works in both views")
        for (code, text) in [(14, "e"), (9, "v"), (38, "j"), (45, "n"), (3, "f"), (49, " ")] as [(UInt16, String)] {
            precondition(zoomed(Press(code: code, text: text)) == action(Press(code: code, text: text)), "\(text) should do the same in both")
        }
        // The palette's matching.
        precondition(BoardAction.score("arch", "Archive 2 chats") == 0)
        precondition(BoardAction.score("later", "Move to Later") == 1)
        precondition(BoardAction.score("gtw", "Go to Working") == 3)
        precondition(BoardAction.score("zzz", "Archive") == nil)
        precondition(BoardAction.score("", "Anything") == 0)
    }

    private static func checkBriefs(now: Date) {
        func chat(_ status: SessionStatus, activity: String) -> Session {
            Session(id: "codex:brief", source: .codex, title: "Brief", detail: "side-eye", status: status,
                    updatedAt: now, route: .url("https://example.com"), activityID: activity)
        }
        let finished = chat(.ready, activity: "turn-1")
        let brief = ChatBrief(headline: "h", story: "s", now: "n", soWhat: "w", basis: CodexBriefs.basis(finished),
                              updated: now.addingTimeInterval(-30))
        precondition(!CodexBriefs.isDue(finished, brief: brief, now: now), "The same turn needs no new brief")
        precondition(!CodexBriefs.isDue(chat(.idle, activity: "turn-1"), brief: brief, now: now),
                     "A reply that goes quiet says nothing new")
        precondition(CodexBriefs.isDue(chat(.needsInput, activity: "turn-1"), brief: brief, now: now),
                     "A question for you is new")
        precondition(CodexBriefs.isDue(chat(.ready, activity: "turn-2"), brief: brief, now: now), "A new turn is new")
        precondition(!CodexBriefs.isDue(chat(.working, activity: "turn-2"), brief: brief, now: now),
                     "A working chat waits a few minutes between briefs")
        precondition(CodexBriefs.isDue(chat(.working, activity: "turn-2"), brief: brief,
                                       now: now.addingTimeInterval(CodexBriefs.workingInterval)))
        precondition(CodexBriefs.isDue(finished, brief: nil, now: now))
        precondition(CodexBriefs.priority(finished, focus: finished.id) == 0)

        let answer = #"{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"{\"headline\":\"Fixed  it\",\"story\":\"Long\\nstory\",\"now\":\"Done\",\"so_what\":\"Ship\"}"}}"#
        precondition(CodexBriefRunner.parse(Data(answer.utf8))
                        == .answer(.init(headline: "Fixed it", story: "Long story", now: "Done", so_what: "Ship")),
                     "\(String(describing: CodexBriefRunner.parse(Data(answer.utf8))))")
        let withTopic = #"{"type":"item.completed","item":{"type":"agent_message","text":"{\"topic\":\"Invoice  rounding\",\"headline\":\"12 tests passed\",\"story\":\"Rounded totals\",\"now\":\"\",\"so_what\":\"Check staging\"}"}}"#
        precondition(CodexBriefRunner.parse(Data(withTopic.utf8))
                     == .answer(.init(headline: "12 tests passed", story: "Rounded totals", now: "",
                                      so_what: "Check staging", topic: "Invoice rounding")))
        let legacy = #"{"chats":{"old":{"headline":"h","story":"s","now":"n","soWhat":"w","basis":"b","updated":0}}}"#
        let saved = try! JSONDecoder().decode(BriefMemory.self, from: Data(legacy.utf8))
        precondition(saved.chats["old"]?.headline == "h" && saved.chats["old"]?.topic == nil)
        precondition(saved.chats["old"]?.notes == nil, "A brief from before Zoom has no notes, so it is written again")
        let withNotes = #"{"type":"item.completed","item":{"type":"agent_message","text":"{\"topic\":\"t\",\"headline\":\"h\",\"story\":\"s\",\"now\":\"\",\"so_what\":\"w\",\"notes\":NOTES}"}}"#
        func parsed(_ notes: String) -> ChatBrief.Answer? {
            let line = withNotes.replacingOccurrences(of: "NOTES", with: notes.replacingOccurrences(of: "\"", with: "\\\""))
            guard case .answer(let answer) = CodexBriefRunner.parse(Data(line.utf8)) else { return nil }
            return answer
        }
        let full = parsed(#"{"verdict":"Pushed, not merged","line":"Two tests still fail","key":"Two tests","reach":"pushed","done":[],"watch":[{"head":"a","detail":"b","stuck":true}],"picture":{"kind":"none","title":"","unit":"","rows":[]},"answers":["Merge it"]}"#)
        precondition(full?.notes?.verdict == "Pushed, not merged" && full?.notes?.reach == .pushed && full?.notes?.isStuck == true)
        precondition(parsed(#"{"verdict":1}"#)?.headline == "h" && parsed(#"{"verdict":1}"#)?.notes == nil,
                     "Notes Side Eye can't read must not cost the brief")
        precondition(CodexBriefRunner.parse(Data(#"{"type":"turn.started"}"#.utf8)) == nil)
        precondition(CodexBriefRunner.tidy("First part is here. Second part runs on and on.", 30) == "First part is here.")
        precondition(CodexBriefRunner.tidy("One long sentence with no end in sight", 20) == "One long sentence w…")
        precondition(CodexBriefRunner.parse(Data(#"{"type":"turn.failed","error":{"message":"Not signed in"}}"#.utf8))
                        == .failure("Not signed in"))
        let arguments = CodexBriefRunner.arguments(model: "m", effort: "low", schema: URL(fileURLWithPath: "/s.json"),
                                                   folder: URL(fileURLWithPath: "/f"), features: true)
        // None of the person's own Codex settings, MCP servers or sandbox choice, and nothing kept.
        for flag in ["--ignore-user-config", "--ephemeral", "read-only", "--output-schema"] {
            precondition(arguments.contains(flag), flag)
        }
        precondition(arguments.last == "-" && arguments.contains("browser_use"))
        precondition(!CodexBriefRunner.arguments(model: "m", effort: "low", schema: URL(fileURLWithPath: "/s.json"),
                                                 folder: URL(fileURLWithPath: "/f"), features: false).contains("--disable"))

        var evidence = SessionEvidence(latestRequest: "Fix the pill", latestOutcome: "Fixed")
        evidence.activityContext = SessionEvidence.codexCompletion
        evidence.earlierRequests = ["Start the sidebar"]
        evidence.earlierReplies = ["The sidebar is up"]
        let request = BriefRequest(session: finished, evidence: evidence, previous: brief)
        for field in ["previous brief", "earlier requests, oldest first", "earlier replies, oldest first", "latest request", "latest reply", "side-eye"] {
            precondition(request.input.contains(field), field)
        }
        precondition(!request.input.contains("live activity") && !request.input.contains("finished its turn"))
        evidence.activityContext = "Codex reports that the latest turn failed."
        precondition(BriefRequest(session: finished, evidence: evidence, previous: brief).input.contains("failed"))
    }

    /// Zoom: what Codex's notes may claim, which chats wait for you, and the order of the list.
    @MainActor private static func checkZoom(now: Date) {
        typealias Row = ChatNotes.Picture.Row
        let source = "Moved 1,626 of 1,900 mails, two checks failed, 40% to 90% after 12 runs"
        var notes = ChatNotes(verdict: "Import stopped at `1,626` mails.", line: "Two checks failed after 12 runs", key: "two checks",
                              reach: .made, done: [.init(head: "Imported", detail: "1626 mails"), .init(head: "Made up", detail: "77 mails")],
                              watch: [.init(head: "Failed checks", detail: "2 checks", stuck: false)], answers: ["Run again"])
        var checked = notes.checked(against: source)
        precondition(checked.verdict == "Import stopped at 1,626 mails" && checked.key == "two checks")
        precondition(checked.done.map(\.head) == ["Imported"], "A number the chat doesn't have takes its point out")
        precondition(checked.watch.count == 1, "Numbers written as words count")
        precondition(checked.answers.isEmpty, "Answers need something to settle")
        notes.watch[0].stuck = true
        notes.answers = ["Run again", "Skip them", "Call 555"]
        checked = notes.checked(against: source)
        precondition(checked.answers == ["Run again", "Skip them"] && checked.key.isEmpty, "Bold words must not favour an option")
        for empty in ["Ready for review", "Waiting on your choice", "No details provided", "Recommendation made",
                      "No concrete progress is recorded", ""] {
            precondition(ChatNotes.fitsAnyChat(empty), empty)
        }
        for real in ["Pushed, not merged", "Two drafts await your choice", "On hold, four blockers", "Order ready for Codex"] {
            precondition(!ChatNotes.fitsAnyChat(real), real)
        }
        notes.verdict = "Done in 9 days"
        precondition(notes.checked(against: source).verdict.isEmpty)
        func kept(_ kind: ChatNotes.Picture.Kind, _ rows: [Row]) -> Bool {
            notes.picture = .init(kind: kind, title: "", unit: "%", rows: rows)
            return notes.checked(against: source).picture.kind == kind
        }
        precondition(kept(.compare, [Row(label: "Before", value: 40, of: 100), Row(label: "After", value: 90, of: 100)]))
        precondition(!kept(.compare, [Row(label: "Before", value: 90, of: 100), Row(label: "After", value: 90, of: 100)]), "Alike shows nothing")
        precondition(!kept(.compare, [Row(label: "Before", value: 41, of: 100), Row(label: "After", value: 90, of: 100)]), "41 is made up")
        precondition(!kept(.compare, [Row(label: "Before", value: 40, of: 100), Row(label: "After", value: 90)]), "One scale for all bars")
        precondition(kept(.checks, [Row(label: "Read", ok: true), Row(label: "Write", ok: true), Row(label: "Ship", ok: false)]))
        precondition(!kept(.checks, [Row(label: "Read", ok: true), Row(label: "Write", ok: true), Row(label: "Ship", ok: true)]))

        func chat(_ id: String, _ status: SessionStatus, unread: Bool = false, stuck: Bool = false, open: Bool = false,
                  project: String = "a") -> ZoomChat {
            let session = Session(id: id, source: .codex, title: id, status: status, updatedAt: now, route: .url("https://example.com"))
            let row = SessionRow(session: session, needsReview: unread)
            return ZoomChat(row: row, projectID: project, project: project, copy: BoardCardCopy(row: row, brief: nil),
                            notes: ChatNotes(verdict: id, watch: stuck || open ? [.init(head: "h", detail: "d", stuck: stuck)] : [],
                                             answers: ["Go"]), story: nil)
        }
        precondition(chat("x", .needsInput).needsYou && chat("x", .ready, stuck: true).needsYou && chat("x", .idle, stuck: true).needsYou)
        precondition(!chat("x", .working, stuck: true).needsYou && chat("x", .working, stuck: true).answers.isEmpty,
                     "An agent at work has your answer already")
        // Without a verdict the chat's own words stand in, and it still waits for you.
        let untitled = Session(id: "u", source: .codex, title: "Rounding", status: .ready, updatedAt: now, route: .url("https://example.com"))
        let bare = ChatNotes(watch: [.init(head: "Pick one", detail: "Round up or down", stuck: true)], answers: ["Round up"])
        let wordless = ZoomChat(row: SessionRow(session: untitled, needsReview: false), projectID: "a", project: "a",
                                copy: BoardCardCopy(row: SessionRow(session: untitled, needsReview: false), brief: nil), notes: bare, story: nil)
        precondition(!bare.isBlank && ChatNotes().isBlank && wordless.needsYou && wordless.answers == ["Round up"] && wordless.verdict == "Rounding")
        let echo = ZoomChat(row: SessionRow(session: untitled, needsReview: false), projectID: "a", project: "a",
                            copy: BoardCardCopy(row: SessionRow(session: untitled, needsReview: false), brief: nil),
                            notes: ChatNotes(verdict: "Rounding underway"), story: nil)
        precondition(echo.verdict == "Rounding", "A verdict that only repeats the chat's name is not shown beside it")
        precondition(chat("x", .ready, open: true).status == .toCheck && chat("x", .ready).status == .seen
                     && chat("x", .ready, unread: true).status == .new && chat("x", .idle).status == .seen
                     && chat("x", .ready, unread: true, open: true).status == .toCheck
                     && chat("x", .working, open: true).status == .working && chat("x", .needsInput).status == .needsYou)
        func subject(_ title: String, _ verdict: String) -> String {
            let session = Session(id: "s", source: .codex, title: title, status: .ready, updatedAt: now, route: .url("https://example.com"))
            let row = SessionRow(session: session, needsReview: false)
            return ZoomChat(row: row, projectID: "a", project: "a", copy: BoardCardCopy(row: row, brief: nil),
                            notes: ChatNotes(verdict: verdict), story: nil).subject
        }
        precondition(subject("Release notes review", "Reviewing the release notes") == "", "The verdict has said the name")
        precondition(subject("Running a second test server", "Starting a second test server") == "", "Nor does one other word help")
        precondition(subject("Invoice rounding", "Migration ready") == "Invoice rounding"
                     && subject("Search speed", "Search answers in 120 ms") == "Search speed")
        func section(_ id: String) -> CockpitSection { CockpitSection(id: id, title: id, counts: "", lead: .quiet, rows: []) }
        let a = [chat("read", .ready), chat("new", .ready, unread: true), chat("stuck", .ready, stuck: true)]
        let b = [chat("asks", .needsInput, project: "b"), chat("busy", .working, project: "b")]
        let projects = [(section("a"), a), (section("b"), b)]
        func ids(only: ZoomStatus? = nil, matching: Set<String>? = nil) -> [[String]] {
            ZoomList.make(projects, only: only, matching: matching).sections.map { $0.chats.map(\.id) }
        }
        precondition(ids() == [["stuck", "new", "read"], ["asks", "busy"]], "\(ids())")
        precondition(ids(only: .needsYou) == [["stuck"], ["asks"]] && ids(only: .working) == [["busy"]])
        precondition(ids(matching: ["busy", "read"]) == [["read"], ["busy"]])
        precondition(ids(only: .needsYou, matching: ["busy", "read"]).isEmpty)
        precondition(ZoomList.make(projects, only: .needsYou).hidden == 3 && ZoomList.make(projects).hidden == 0)
        precondition(ZoomDepth.verdict.stepped(-1) == .verdict && ZoomDepth.line.stepped(1) == .all && ZoomDepth.all.stepped(1) == .all)

        // Notes count while they are about the current turn, which for a working chat is any time since it began.
        let defaults = UserDefaults(suiteName: "side-eye.zoom-self-test.\(UUID().uuidString)")
        precondition(BoardModel(defaults: defaults, briefed: true).mode == .zoom && BoardModel(defaults: defaults).mode == .columns)
        let model = BoardModel(defaults: defaults, briefed: true)
        model.mode = .columns
        model.depth = .line
        model.only = .needsYou
        let again = BoardModel(defaults: defaults, briefed: true)
        precondition(again.mode == .columns && again.depth == .line && again.only == nil,
                     "The board remembers its view, and opens with every chat in it")
    }

    private static func checkProjects(now: Date) {
        func session(_ id: String, _ source: Source, _ title: String, _ detail: String = "",
                     repository: String? = nil, ago: TimeInterval = 0) -> Session {
            Session(id: id, source: source, title: title, detail: detail, status: .ready,
                    updatedAt: now.addingTimeInterval(-ago), route: .url("https://example.com"), repository: repository)
        }
        precondition(ProjectSorter.key("Side Eye") == ProjectSorter.key("side-eye") && ProjectSorter.key("Side_Eye!") == "sideeye")
        precondition(ProjectSorter.match("acme-web", among: ["Acme", "Rocky"]) == "Acme")
        precondition(ProjectSorter.match("acm", among: ["Acme"]) == nil && ProjectSorter.match("tv", among: ["T"]) == nil,
                     "Short names should not swallow others")
        precondition(ProjectSorter.canonical(" \"acme API\". ", known: ["Acme"]) == "Acme")
        precondition(ProjectSorter.canonical("Other", known: []) == nil && ProjectSorter.canonical("Cursor", known: []) == nil
                     && ProjectSorter.canonical("  ", known: []) == nil, "Answers that name no project leave the chat unsorted")
        precondition(ProjectSorter.canonical("Rocky", known: ["Acme"]) == "Rocky")
        precondition(ProjectSorter.canonical("Review Doppelganger Branch", known: ["Doppelganger", "Rocky"]) == "Doppelganger",
                     "An answer that names a known project inside it belongs to it")

        precondition(ProjectSorter.pretty("side-eye") == "Side Eye" && ProjectSorter.pretty("TwoNote") == "TwoNote"
                     && ProjectSorter.pretty("writing") == "Writing")

        let base = session("base", .claude, "Audit the export", "Terminal  ·  doppelganger", ago: 60)
        let api = session("api", .claude, "Fix webhook retries", "Terminal  ·  doppelganger-api", ago: 10)
        let hardware = session("hw", .cursor, "Firmware pairing", "hardware", repository: "Doppelganger-Technologies/hardware")
        let billing = session("billing", .claude, "Invoice job", "Terminal  ·  billing-svc")
        let eye = session("eye", .codex, "Cockpit", "side-eye")
        let quest = session("quest", .codex, "Map", "side-quest")
        let note = session("note", .antigravity, "Offline sync", "TwoNote")
        let rockyAPI = session("rapi", .codex, "Graph", "rocky-api")
        let rockyWeb = session("rweb", .codex, "Landing", "rocky-web")
        let cursor = session("cursor", .cursor, "Onboarding flow redesign", ago: 5)
        let grok = session("grok", .grok, "Weekly digest", ago: 50)
        let all = [base, api, hardware, billing, eye, quest, note, rockyAPI, rockyWeb, cursor, grok]

        var memory = ProjectMemory(owners: ["billingsvc": "Doppelganger-Technologies"])
        let before = ProjectSorter.assign(all, memory: memory)
        let expected = ["base": "Doppelganger", "api": "Doppelganger", "hw": "Doppelganger", "billing": "Doppelganger",
                        "eye": "Side Eye", "quest": "Side Quest", "note": "TwoNote", "rapi": "Rocky", "rweb": "Rocky"]
        precondition(before == expected,
                     "Folders settle their projects by name, shared first word and GitHub owner, without the model: \(before)")
        let due = ProjectSorter.due(all, in: memory, now: now)
        precondition(due.map(\.id) == ["cursor", "grok"], "Only chats without a folder go to the model: \(due.map(\.id))")
        precondition(ProjectSorter.due(all, in: memory, now: now, retryAfter: ["cursor": now.addingTimeInterval(60)])
                        .map(\.id) == ["grok"], "A chat waiting to retry is skipped")
        let known = ProjectSorter.known(all, memory: memory)
        precondition(known["Doppelganger"] == ["billing-svc", "doppelganger", "doppelganger-api", "hardware"], "\(known)")

        let (learned, unsorted) = ProjectSorter.learning(["1": "doppelganger app", "2": "other"], for: due, into: memory,
                                                         known: Array(known.keys), now: now)
        memory = learned
        precondition(unsorted == ["grok"], "\(unsorted)")
        let after = ProjectSorter.assign(all, memory: memory)
        precondition(after["cursor"] == "Doppelganger" && after["grok"] == nil, "\(after)")
        precondition(ProjectSorter.due(all, in: memory, now: now).map(\.id) == ["grok"], "Only what is unsorted is asked again")
        let staff = session("staff", .grok, "Chief of Staff · Doppelganger")
        let staffed = ProjectSorter.learning(["1": "Chief of Staff"], for: [staff], into: memory, known: Array(known.keys), now: now).memory
        precondition(ProjectSorter.assign([base, staff], memory: staffed)["staff"] == "Doppelganger",
                     "A known project in the title wins over a new name from the model")
        let renamed = session("cursor", .cursor, "Billing export", ago: 5)
        precondition(ProjectSorter.assign([renamed], memory: memory).isEmpty, "A renamed chat is sorted again")
        let merged = ProjectSorter.learning(["1": "Acme", "2": "Acme API"], for: [cursor, grok], into: ProjectMemory(),
                                            known: [], now: now).memory
        precondition(merged.chats.values.allSatisfy { $0.project == "Acme" }, "Names of one product in one batch should merge")
        let old = #"{"chats":{},"folders":{"doppelganger":"Audit"}}"#
        precondition((try? JSONDecoder().decode(ProjectMemory.self, from: Data(old.utf8))) == ProjectMemory(),
                     "What an earlier build learned about folders is dropped")

        let sections = CockpitModel.sections(all.map { SessionRow(session: $0, needsReview: false) }, grouping: .project,
                                             query: "doppelganger onboarding", project: { after[$0.id] })
        precondition(sections.flatMap(\.rows).map(\.id) == ["cursor"], "Search should match a chat's project")

        precondition(GitRemote.repository(fromURL: "https://github.com/Acme-Inc/hardware.git") == "Acme-Inc/hardware")
        precondition(GitRemote.repository(fromURL: "git@github.com:acme/web") == "acme/web")
        precondition(GitRemote.repository(fromURL: "/srv/repo") == nil)
        precondition(GitRemote.remote(inConfig: """
        [core]
        \turl = nope
        [remote "upstream"]
        \turl = https://github.com/other/fork.git
        [remote "origin"]
        \turl = git@github.com:acme/api.git
        """) == "acme/api")

        let place = CursorPlace(workspace: "/Users/x/acme-wt", repoRoot: "/Users/x/acme", remoteUrl: "https://github.com/Acme/acme")
        precondition(DesktopProvider.cursorDetail(isCloud: false, place: place) == "acme")
        precondition(DesktopProvider.cursorDetail(isCloud: true, place: place) == "Cloud agent  ·  acme")
        precondition(DesktopProvider.cursorDetail(isCloud: false, place: nil) == "" && DesktopProvider.cursorDetail(isCloud: true, place: nil) == "Cloud agent")
        let roster = #"x\n{"snapshot":{"agents":[{"sessionId":"00000000-0000-4000-8000-000000000001","title":"A","workspace":{"odd":1},"repoRoot":"/Users/x/acme","remoteUrl":"https://github.com/Acme/acme"}]}}"#
        precondition(DesktopProvider.cursorRosterRows(in: roster.replacingOccurrences(of: "\\n", with: "\n"))?.first?.place?.folder == "acme",
                     "A Cursor folder field in an unknown shape should not cost the chat")

        let hints = (1...8).map { ProjectHint(id: "\($0)", app: "Codex", folder: "f\($0)", title: "t\($0)", summary: nil) }
        guard let body = LocalSummaryEngine.projectRequest(hints, known: ["Acme": ["acme-web"]]),
              let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let schema = request["json_schema"] as? [String: Any], let required = schema["required"] as? [String] else {
            preconditionFailure("The project request should be JSON with a schema")
        }
        precondition(required == (1...8).map(String.init))
        precondition(LocalSummaryEngine.projectRequest(Array(repeating: hints[0], count: 10), known: [:]) == nil,
                     "Batches stop at nine so their numbers stay in order")
        precondition(LocalSummaryEngine.projectAnswers(#"{"1":"Acme","2":3}"#) == ["1": "Acme"])
    }

    private static func checkPalette(now: Date) {
        let suite = "side-eye.palette-self-test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }
        let store = SessionStore(defaults: defaults)
        let reply = sample("reply", .codex, "Export retry", .ready, now, completedAt: now)
        let working = sample("working", .claude, "Billing cleanup", .working, now)
        store.ingest([reply, working], now: now)

        store.selectedID = reply.id
        store.openPalette()
        precondition(store.paletteTarget?.id == reply.id && store.selectedPaletteEntry?.action == .command(.open),
                     "The palette should open on the selected chat with Open first")
        precondition(!store.paletteEntries.contains { if case .chat = $0.action { true } else { false } },
                     "Chats appear only once you type")
        store.typeInPalette("billing")
        precondition(store.paletteEntries.map(\.action) == [.chat(working.id)], "Typing a name should find the chat")
        precondition(store.paletteEntries.first?.key == nil, "Chats in the palette carry no row number; digits type there")
        store.deleteInPalette()
        precondition(store.palette?.query == "billin", "Delete should remove one character")
        store.typeInPalette("g cleanup")
        store.deleteWordInPalette()
        precondition(store.palette?.query == "billing ", "⌥⌫ should remove the last word in the palette")
        store.clearPaletteQuery()
        precondition(store.palette?.query == "", "⌘⌫ should clear the palette query")
        precondition(OverlayController.sanitizedQueryText("fix\n#42") == "fix #42"
                     && SessionStore.droppingLastWord(from: "pr-128") == "pr-"
                     && SessionStore.droppingLastWord(from: "pr-") == "pr",
                     "Paste sanitation and word deletion should handle lines and punctuation")
        store.closePalette()

        store.openPalette(choosingLater: true)
        let times = store.paletteEntries
        precondition(times.first?.title == "In an hour" && times.last?.action == .later(nil),
                     "Later until should offer times, ending with no date")
        store.closePalette()

        precondition(store.deferSession(reply, until: now.addingTimeInterval(3_600)))
        precondition(store.count(for: .later) == 1 && store.returnDate(for: reply.id) != nil)
        store.ingest([reply, working], now: now.addingTimeInterval(1_800))
        precondition(store.count(for: .later) == 1, "A chat stays in Later until its time")
        store.ingest([reply, working], now: now.addingTimeInterval(3_700))
        precondition(store.count(for: .later) == 0 && store.rows.first { $0.id == reply.id }?.needsReview == true,
                     "A chat should come back from Later on time, marked unread")

        let archive = SessionStore(defaults: nil)
        var read = sample("read", .codex, "Read reply", .ready, now, completedAt: now)
        read.reviewedBySource = true
        archive.ingest([read, working], now: now)
        archive.selectedID = read.id
        archive.openPalette()
        precondition(archive.paletteEntries.contains { $0.action == .command(.archiveRead) },
                     "The palette should offer Archive all read while the Inbox holds read replies")
        archive.closePalette()
        archive.hide(read)
        archive.setFilter(.archive)
        archive.selectedID = read.id
        archive.openPalette()
        precondition(Array(archive.paletteEntries.map(\.action).prefix(2)) == [.command(.open), .command(.restore)],
                     "In Archive the palette should offer Open and Restore")
    }

    private static func checkAttentionMarkers(now: Date) {
        let store = SessionStore(defaults: nil)
        let input = sample("input", .claude, "Approve the update", .needsInput, now.addingTimeInterval(-5))
        let earlierInput = sample("earlier-input", .claude, "Approve the migration", .needsInput, now.addingTimeInterval(-35))
        let reply = sample("reply", .codex, "Check the export", .ready, now, completedAt: now.addingTimeInterval(-100))
        var readReply = sample("read-reply", .cursor, "Checked the settings", .ready, now.addingTimeInterval(-10))
        readReply.reviewedBySource = true
        let flagged = sample("flagged", .grok, "Research options", .working, now)
        store.ingest([input, earlierInput, reply, readReply, flagged], now: now)
        store.markUnread(flagged)

        precondition(store.nextActionID == input.id && store.attentionCount == 4)
        precondition(store.latestReplyID == readReply.id, "Latest reply should include read replies and fall back to their update time")
        precondition([input.id, earlierInput.id, readReply.id, reply.id, flagged.id].enumerated()
                        .allSatisfy { store.session(in: $0.offset + 1)?.id == $0.element },
                     "Rows should follow their groups: requests, finished replies, then working, newest first")
        store.markRead(input)
        precondition(store.nextActionID == earlierInput.id && store.session(in: 1)?.id == input.id
                     && store.attentionCount == 4, "Reading moves the next action, not the row")
        precondition(!store.isAttentionPending(for: input), "Reading pending input should still dismiss its nudge")
        store.acknowledge(earlierInput)
        precondition(store.nextActionID == reply.id && store.nextAttention()?.id == reply.id,
                     "An unread reply comes before requests you have already read")
        store.markRead(reply)
        precondition(store.nextActionID == input.id && store.attentionCount == 3)
        precondition(store.nextAttention()?.id == flagged.id, "The global shortcut should still follow the unread queue")

        store.setFilter(.toReview)
        precondition(store.nextActionID == nil && store.latestReplyID == nil && store.attentionCount == 3)
        store.markUnread(reply)
        precondition(store.nextActionID == reply.id && store.latestReplyID == reply.id && store.attentionCount == 4)
        store.setQuery("settings")
        precondition(store.nextActionID == nil && store.latestReplyID == nil)
        store.setFilter(.all)
        precondition(store.nextActionID == nil && store.latestReplyID == readReply.id)
        store.setQuery("")
        store.setFilter(.needsInput)
        precondition(store.nextActionID == input.id && store.latestReplyID == nil && store.count(for: .needsInput) == 2)
        store.setFilter(.all)
        store.hide(input)
        store.hide(earlierInput)
        store.markRead(reply)
        precondition(store.nextActionID == flagged.id && store.latestReplyID == readReply.id && store.attentionCount == 1)
    }

    /// A Claude reply that ends with a question for you is listed under Needs you, once Claude Desktop's
    /// note on that reply says so. It is the same finished turn, so it keeps its read mark.
    private static func checkClosingQuestions(now: Date) {
        func file(_ fields: String) -> Data {
            Data(("{\"title\": \"Plan the offsite\", \"completedTurns\": 3, " + fields + "}").utf8)
        }
        func note(_ category: String, for reply: String) -> String {
            "\"postTurnSummary\": {\"status_category\": \"\(category)\", \"summarizes_uuid\": \"\(reply)\", "
                + "\"needs_action\": \"Pick a date for the offsite\"}"
        }
        precondition(ClaudeProvider.endsAwaitingPerson(desktopFile: file("\"lastAssistantUuid\": \"reply-2\", " + note("blocked", for: "reply-2"))),
                     "A reply noted as waiting on you should count")
        precondition(!ClaudeProvider.endsAwaitingPerson(desktopFile: file("\"lastAssistantUuid\": \"reply-3\", " + note("blocked", for: "reply-2"))),
                     "A note about an earlier reply should not count for the newest one")
        precondition(!ClaudeProvider.endsAwaitingPerson(desktopFile: file("\"lastAssistantUuid\": \"reply-2\", " + note("completed", for: "reply-2")))
                     && !ClaudeProvider.endsAwaitingPerson(desktopFile: file("\"lastAssistantUuid\": \"reply-2\", " + note("review_ready", for: "reply-2"))),
                     "A reply that only hands work back belongs under Review")
        precondition(!ClaudeProvider.endsAwaitingPerson(desktopFile: file("\"lastAssistantUuid\": \"reply-2\""))
                     && !ClaudeProvider.endsAwaitingPerson(desktopFile: file("\"lastAssistantUuid\": \"reply-2\", \"postTurnSummary\": \"blocked\"")),
                     "No note, or one in an unknown shape, should leave the chat under Review")

        let store = SessionStore(defaults: nil)
        var read = sample("asked-read", .claude, "Plan the offsite", .needsInput, now.addingTimeInterval(-40), activityID: "7:1")
        read.reviewedBySource = true
        var unread = sample("asked-unread", .claude, "Draft the invitation", .needsInput, now.addingTimeInterval(-20), activityID: "8:1")
        unread.reviewedBySource = false
        store.ingest([read, unread], now: now)
        precondition(store.count(for: .needsInput) == 2, "A closing question stays under Needs you whether or not you have read it")
        precondition(!store.isAttentionPending(for: read) && store.isAttentionPending(for: unread) && store.nextActionID == unread.id,
                     "Only the closing question you have not read in Claude should ask for attention")

        // The reply shows under Review as soon as it finishes, and moves when the note arrives a moment later.
        let moving = SessionStore(defaults: nil)
        moving.ingest([], now: now)
        var nudges: [SessionStatus] = []
        moving.onAttention = { nudges += $0.map(\.status) }
        let finished = sample("closing", .claude, "Book the venue", .ready, now, activityID: "9:1", completedAt: now)
        let asking = sample("closing", .claude, "Book the venue", .needsInput, now, activityID: "9:1", completedAt: now)
        moving.ingest([finished], now: now)
        moving.ingest([asking], now: now.addingTimeInterval(4))
        precondition(nudges == [.ready, .needsInput] && moving.count(for: .needsInput) == 1,
                     "An unread reply should nudge when it finishes and again when it turns out to be a question")

        let quiet = SessionStore(defaults: nil)
        quiet.ingest([], now: now)
        var quietNudges = 0
        quiet.onAttention = { quietNudges += $0.count }
        var finishedRead = finished, askingRead = asking
        finishedRead.reviewedBySource = true
        askingRead.reviewedBySource = true
        quiet.ingest([finishedRead], now: now)
        quiet.ingest([askingRead], now: now.addingTimeInterval(4))
        precondition(quietNudges == 0 && quiet.count(for: .needsInput) == 1,
                     "A reply you are already reading in Claude should move to Needs you without a nudge")
    }

    private static func checkLater(now: Date) {
        let suite = "side-eye.later-self-test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }

        let store = SessionStore(defaults: defaults)
        let input = sample("z-input", .claude, "Approval requested", .needsInput, now,
                           stateSummary: "Private summary stays in memory.")
        let review = sample("review", .codex, "Review export", .ready, now)
        let working = sample("a-working", .cursor, "Fix layout", .working, now)
        store.ingest([input, review, working], now: now)
        precondition(store.toggleLater(input) == true && store.toggleLater(working) == true)
        precondition(store.count(for: .all) == 1 && store.count(for: .later) == 2 && store.workingCount == 0)
        precondition(store.attentionCount == 1 && store.count(for: .needsInput) == 0 && store.count(for: .toReview) == 1)
        precondition(store.nextAttention()?.id == review.id && !store.isAttentionPending(for: input))

        store.setFilter(.later)
        precondition(store.nextActionID == nil && store.sections.map(\.group) == [nil]
                     && store.shownRows.map(\.id) == [working.id, input.id],
                     "Later should be one flat list, most recently saved first")
        precondition(store.deferSession(review, until: now.addingTimeInterval(3_600))
                     && store.shownRows.map(\.id) == [review.id, working.id, input.id],
                     "Chats with a return time should lead Later, soonest first")
        precondition(store.undoHide() && store.shownRows.map(\.id) == [working.id, input.id])
        store.setQuery("")
        precondition(store.isSearching && store.query.isEmpty && store.shownRows.count == 2)
        store.setQuery("approval")
        precondition(store.session(in: 1)?.id == input.id && store.removeTarget(allowSelection: true)?.id == input.id)
        store.setQuery(nil)
        precondition(!store.isSearching && store.query.isEmpty && store.shownRows.count == 2)

        let finished = sample(input.id, .claude, input.title, .ready, now, activityID: "finished")
        store.onAttention = { _ in preconditionFailure("Deferred chats must not nudge") }
        store.ingest([finished, review, working], now: now)
        precondition(store.count(for: .toReview) == 1 && !store.isAttentionPending(for: finished))
        store.hide(finished)
        precondition(store.count(for: .later) == 1 && store.undoHide() && store.count(for: .later) == 2)
        precondition(store.toggleLater(finished) == false && store.count(for: .toReview) == 2)
        precondition(store.undoHide() && store.count(for: .later) == 2 && store.count(for: .toReview) == 1)

        let reloaded = SessionStore(defaults: defaults)
        reloaded.ingest([], now: now)
        reloaded.setFilter(.later)
        guard let saved = reloaded.shownRows.first(where: { $0.id == input.id })?.session else {
            preconditionFailure("Deferred chat should survive a missing source")
        }
        precondition(saved.route == input.route && saved.status == .unknown && saved.stateSummary == nil)
        precondition(reloaded.toggleLater(saved) == false)
        reloaded.setFilter(.all)
        precondition(reloaded.session(in: 1) == nil && reloaded.attentionCount == 0,
                     "A restored chat without a live status stays out of the Inbox")
        reloaded.setQuery(input.title)
        precondition(reloaded.session(in: 1)?.id == input.id, "Search should still find it")
        reloaded.setQuery(nil)
        precondition(reloaded.undoHide() && reloaded.shownRows.isEmpty && reloaded.count(for: .later) == 2)
    }

    private static func checkLaterReturns(now: Date) {
        let store = SessionStore(defaults: nil)
        let project = sample("cursor:bc-project", .cursor, "Landing page", .ready, now,
                             completedAt: now.addingTimeInterval(-600))
        let asked = sample("asked", .claude, "Approve the update", .needsInput, now.addingTimeInterval(-60))
        let running = sample("running", .codex, "Long run", .working, now)
        store.ingest([project, asked, running], now: now)
        precondition(store.toggleLater(asked) == true && store.toggleLater(running) == true
                     && store.toggleLater(project) == true && store.count(for: .later) == 3)

        var nudged: [String] = []
        store.onAttention = { nudged += $0.map(\.id) }
        let later = now.addingTimeInterval(3_600)
        let progress = sample(running.id, .codex, running.title, .working, later)
        store.ingest([project, asked, progress], now: later)
        precondition(store.count(for: .later) == 3 && nudged.isEmpty,
                     "Rescanning, a request you already saw and progress on a run must not leave Later")

        let finished = sample(project.id, .cursor, project.title, .ready, later, activityID: "turn-2", completedAt: later)
        store.ingest([finished, asked, progress], now: later)
        precondition(store.count(for: .later) == 2 && store.rows.first { $0.id == project.id }?.needsReview == true,
                     "A new finished turn should bring a chat back from Later, unread")
        precondition(nudged == [project.id], "The turn that brings a chat back from Later should nudge")
        precondition(!store.undoHide(), "Undo must not send a returned chat back to Later")

        let done = sample(running.id, .codex, running.title, .ready, later.addingTimeInterval(300),
                          completedAt: later.addingTimeInterval(300))
        let askedAgain = sample(asked.id, .claude, asked.title, .needsInput, later.addingTimeInterval(300))
        store.ingest([finished, askedAgain, done], now: later.addingTimeInterval(300))
        precondition(store.count(for: .later) == 0 && store.count(for: .all) == 3,
                     "The end of a run and a new request should each bring their chat back from Later")

        // A return time is no reason to hide new work either.
        precondition(store.deferSession(done, until: later.addingTimeInterval(86_400)) && store.count(for: .later) == 1)
        let again = sample(running.id, .codex, running.title, .ready, later.addingTimeInterval(900), activityID: "turn-3",
                           completedAt: later.addingTimeInterval(900))
        store.ingest([finished, askedAgain, again], now: later.addingTimeInterval(900))
        precondition(store.count(for: .later) == 0 && store.returnDate(for: running.id) == nil,
                     "New work should bring a chat back before its return time")

        // Archived and in Later: it stays away until the archive would let it go as well.
        let quiet = sample("quiet", .grok, "Quiet chat", .ready, now, completedAt: now.addingTimeInterval(-900))
        store.ingest([finished, askedAgain, again, quiet], now: later.addingTimeInterval(900))
        precondition(store.toggleLater(quiet) == true)
        store.setFilter(.later)
        store.hide(quiet)
        store.setFilter(.all)
        store.ingest([finished, askedAgain, again, quiet], now: later.addingTimeInterval(960))
        precondition(store.count(for: .archive) == 1 && !store.rows.contains { $0.id == quiet.id })
        let quietDone = sample(quiet.id, .grok, quiet.title, .ready, later.addingTimeInterval(1_200), activityID: "turn-2",
                               completedAt: later.addingTimeInterval(1_200))
        store.ingest([finished, askedAgain, again, quietDone], now: later.addingTimeInterval(1_200))
        precondition(store.count(for: .archive) == 0 && store.count(for: .later) == 0 && store.count(for: .all) == 4,
                     "New work should bring back a chat that was both in Later and archived")
    }

    private static func checkLegacyMigration() {
        let suite = "side-eye.migration-self-test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }
        defaults.set("kept", forKey: "existing")
        let old: [String: Any] = ["pinnedSessionIDs": ["a", "b"], "existing": "old", "grokMainAgentsOnly": true]
        precondition(LegacySettings.migrate(from: old, into: defaults) == 2
                     && defaults.stringArray(forKey: "pinnedSessionIDs") == ["a", "b"]
                     && defaults.bool(forKey: "grokMainAgentsOnly") && defaults.string(forKey: "existing") == "kept",
                     "Settings should carry over from the old identifier without overwriting newer ones")
        precondition(LegacySettings.migrate(from: ["later": true], into: defaults) == 0 && defaults.object(forKey: "later") == nil,
                     "The migration should run once")
    }

    private static func checkGrokWorking(now: Date) {
        let sent = GrokTail(fromUser: true, text: "search the archive in depth", date: now.addingTimeInterval(-20))
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: false, agentRepliedLast: false, tail: sent, now: now) == .working,
                     "A message you just sent should show the agent working")
        let progress = GrokTail(fromUser: false, text: "The deep archive search is running and will take a few minutes.",
                                date: now.addingTimeInterval(-60))
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: true, agentRepliedLast: true, tail: progress, now: now) == .working,
                     "A progress note should keep the agent working")
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: true, agentRepliedLast: true, tail: progress,
                                                now: now.addingTimeInterval(20 * 60)) == .ready,
                     "A progress note with nothing after it should stop counting as work")
        let answer = GrokTail(fromUser: false, text: "I've moved the pharmacy stop to your walk home. Here's the new plan for today.",
                              date: now.addingTimeInterval(-60))
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: true, agentRepliedLast: true, tail: answer, now: now) == .ready)
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: false, agentRepliedLast: true, tail: answer,
                                                now: now) == .ready, "Reading a Grok reply must keep it in Review")
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: false, agentRepliedLast: false, tail: sent,
                                                now: now.addingTimeInterval(3_600)) == .idle,
                     "An old message of yours with no reply is not work in progress")
        func status(_ tail: GrokTail, after seconds: TimeInterval = 0) -> SessionStatus {
            DesktopProvider.grokStatus(awaitingInput: false, unread: true, agentRepliedLast: !tail.fromUser, tail: tail,
                                       now: now.addingTimeInterval(seconds))
        }
        let fresh = GrokTail(fromUser: false, text: answer.text, date: now.addingTimeInterval(-5))
        precondition(status(fresh) == .working && status(fresh, after: 30) == .ready,
                     "A reply should settle for a few seconds before it counts as finished")
        let ack = GrokTail(fromUser: false, text: "Mache ich, einen Moment.", date: now.addingTimeInterval(-120), opensReply: true)
        precondition(status(ack) == .working && status(ack, after: 240) == .ready,
                     "A short first reply is probably not the last, whatever language it is in")
        let report = GrokTail(fromUser: false, text: String(repeating: "Detail. ", count: 60),
                              date: now.addingTimeInterval(-60), opensReply: true)
        precondition(status(report) == .ready, "A long first reply is an answer, not an acknowledgement")
        precondition(status(progress, after: 5 * 60) == .ready, "A progress note should not hold Working past five minutes")
        let mine = GrokTail(fromUser: true, text: "any update?", date: now.addingTimeInterval(-11 * 60))
        let handoff = GrokTail(fromUser: true, text: "sync done", date: now.addingTimeInterval(-11 * 60), fromAgent: true)
        precondition(DesktopProvider.grokStatus(awaitingInput: false, unread: false, agentRepliedLast: false, tail: mine, now: now) == .idle
                     && status(handoff) == .working && status(handoff, after: 5 * 60) != .working,
                     "A request from another agent may take longer to answer than one from you")
        let streaming = GrokTail(fromUser: false, text: String(repeating: "Long answer. ", count: 60),
                                 date: now.addingTimeInterval(-90), isStreaming: true)
        precondition(status(streaming) == .working, "A message Grok Bot is still writing means the agent is working")
        precondition(!DesktopProvider.grokAgentSpokeLast("t1093u") && DesktopProvider.grokAgentSpokeLast("t1093s3811")
                     && DesktopProvider.grokAgentSpokeLast("agent-outbound-example") && !DesktopProvider.grokAgentSpokeLast(nil))
        precondition(DesktopProvider.grokStatus(awaitingInput: true, unread: true, agentRepliedLast: false, tail: sent, now: now) == .needsInput)
        let afterAnswer = GrokTail(fromUser: false, text: nil, date: now.addingTimeInterval(-60), answeredWidget: true)
        precondition(status(afterAnswer) == .working, "Once you answer its question, the agent owes the next message")
        precondition(DesktopProvider.soundsInProgress("Great, I'll create the Trip bot first and then write the packing list.")
                     && DesktopProvider.soundsInProgress("Hi Sam! I'm starting on the packing list now: checking the forecast.")
                     && !DesktopProvider.soundsInProgress("The list is ready. Tell me if anything looks off and I'll fix it.")
                     && !DesktopProvider.soundsInProgress("Here is the plan, which I'll follow once you approve it."),
                     "A promise counts at the start of any sentence, not in the middle of one")
        precondition(DesktopProvider.soundsInProgress("Moving the pharmacy stop to the walk home now.")
                     && DesktopProvider.soundsInProgress("I’ll dig through the archive for anything that's missing.")
                     && !DesktopProvider.soundsInProgress("Done. Your calendar has the dentist at 3."))
    }

    private static func checkArchiveReturns(now: Date) {
        let store = SessionStore(defaults: nil)
        let project = sample("cursor:bc-project", .cursor, "Docs site", .ready, now,
                             completedAt: now.addingTimeInterval(-600))
        let quiet = sample("quiet", .codex, "Quiet chat", .idle, now)
        store.ingest([project, quiet], now: now)
        store.hide(project)
        store.hide(quiet)
        precondition(store.count(for: .archive) == 2 && store.rows.isEmpty)

        let later = now.addingTimeInterval(3_600)
        let touched = sample(quiet.id, .codex, quiet.title, .idle, later)
        store.ingest([project, touched], now: later)
        precondition(store.count(for: .archive) == 2, "Rescanning or touching a chat must not bring it back")

        let finished = sample(project.id, .cursor, project.title, .ready, later, activityID: "turn-2",
                              completedAt: later)
        store.ingest([finished, touched], now: later)
        precondition(store.count(for: .archive) == 1 && store.rows.map(\.id) == [project.id]
                     && store.rows.first?.needsReview == true,
                     "A new finished turn should bring an archived chat back, unread")

        let running = sample("running", .claude, "Long run", .working, later)
        store.ingest([finished, touched, running], now: later)
        store.hide(running)
        let progress = sample(running.id, .claude, running.title, .working, later.addingTimeInterval(300))
        store.ingest([finished, touched, progress], now: later.addingTimeInterval(300))
        precondition(store.count(for: .archive) == 2, "Progress on a run you archived must not bring it back")
        let done = sample(running.id, .claude, running.title, .ready, later.addingTimeInterval(600),
                          completedAt: later.addingTimeInterval(600))
        store.ingest([finished, touched, done], now: later.addingTimeInterval(600))
        precondition(store.count(for: .archive) == 1, "The end of that run should bring it back")
        let restarted = sample(quiet.id, .codex, quiet.title, .working, later.addingTimeInterval(30))
        precondition(SessionStore.hasActivity(restarted, after: later) && !SessionStore.hasActivity(touched, after: now),
                     "A new run on a quiet archived chat should bring it back")

        let asking = sample(quiet.id, .codex, quiet.title, .needsInput, later.addingTimeInterval(60))
        store.ingest([finished, asking, done], now: later.addingTimeInterval(660))
        precondition(store.count(for: .archive) == 0 && store.rows.count == 3,
                     "An agent asking for input should bring its chat back")
    }

    /// A search from the Inbox looks through the Archive too. Archived chats come after every chat that
    /// is still active, say that they are archived, and can only be opened or restored.
    private static func checkSearchFindsArchive(now: Date) {
        let store = SessionStore(defaults: nil)
        let live = sample("live", .codex, "Harbor signup notes", .ready, now, completedAt: now)
        let idle = sample("idle", .cursor, "Tide table import", .idle, now)
        let old = sample("old", .claude, "Signup form copy", .ready, now.addingTimeInterval(-600),
                         completedAt: now.addingTimeInterval(-600))
        let older = sample("older", .codex, "Signup email draft", .idle, now.addingTimeInterval(-900))
        store.ingest([live, idle, old, older], now: now)
        store.hide(older)
        store.hide(old)
        precondition(store.isArchived(old.id) && store.isArchived(older.id) && !store.isArchived(live.id))

        store.setQuery("")
        precondition(Set(store.shownRows.map(\.id)) == [live.id, idle.id],
                     "A search with nothing typed yet lists the Inbox alone")
        store.setQuery("signup")
        precondition(store.shownRows.map(\.id) == [live.id, old.id, older.id],
                     "Archived chats follow every active match, however well their titles match")
        precondition(store.selectedID == live.id, "Return opens the best active match")
        store.selectedID = old.id
        precondition(store.removeTarget(allowSelection: true) == nil && store.nextActionID != old.id,
                     "An archived chat found by a search is not archived, saved for later or starred from there")
        store.setQuery("archived")
        precondition(store.shownRows.map(\.id) == [old.id, older.id], "Typing “archived” lists what a search finds there")

        store.setFilter(.later)
        store.setQuery("signup")
        precondition(store.shownRows.isEmpty, "Other tabs search their own list")
        store.setFilter(.all)
        precondition(store.shownRows.map(\.id) == [live.id, old.id, older.id])
        guard let found = store.session(id: old.id) else { preconditionFailure("Missing archived chat") }
        precondition(store.restoreArchived(found) && !store.isArchived(old.id))
        precondition(store.shownRows.map(\.id) == [old.id, live.id, older.id],
                     "A restored chat takes its place among the active matches")

        store.setQuery(nil)
        precondition(!store.shownRows.contains { $0.id == older.id }, "Outside a search the Inbox lists no archived chat")
        store.openPalette()
        store.typeInPalette("signup")
        precondition(store.paletteEntries.map(\.action) == [.chat(old.id), .chat(live.id), .chat(older.id)],
                     "The palette finds archived chats too, after the active ones")
        precondition(store.paletteEntries.last?.state == "Archived" && store.paletteEntries.first?.state != "Archived")
        store.closePalette()
    }

    private static func sampleHistory() -> ChatHistory {
        let old = Date().addingTimeInterval(-400 * 86_400)
        let chats = [sample("harbor", .codex, "Harbor map", .idle, old),
                     sample("tide", .cursor, "Harbor tide tables", .idle, old.addingTimeInterval(-86_400))]
        return ChatHistory { _ in chats }
    }

    static func waitForHistory(_ store: SessionStore, in place: ChatHistory.Place) async {
        for _ in 0..<100 where store.searchingHistory(in: place) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        precondition(!store.searchingHistory(in: place))
        await Task.yield()
    }

    private static func checkHistorySearch(now: Date) {
        let suite = "side-eye.history-search.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { discard(defaults, suite: suite) }
        let store = SessionStore(defaults: defaults)
        let live = sample("live", .codex, "Harbor plan", .working, now)
        let later = sample("later", .cursor, "Harbor pilot", .ready, now)
        let archived = sample("archive", .claude, "Harbor update", .ready, now)
        let past = now.addingTimeInterval(-400 * 86_400)
        let old = Session(id: "old", source: .codex, title: "Harbor charts", detail: "Tides",
                          status: .idle, updatedAt: past, route: .url("codex://threads/old"))
        let other = sample("other", .cursor, "Study harbor maps", .idle, past.addingTimeInterval(60))
        let grok = sample("grok", .grok, "Harbor winds", .idle, past)
        var automation = sample("auto", .codex, "Harbor schedule", .idle, past)
        automation.isAutomationRun = true
        let catalog = [old, other, grok, automation, live, later, archived, old]
        store.chatHistory = ChatHistory { _ in catalog }
        store.ingest([live, later, archived], now: now)
        store.hide(archived)
        precondition(store.toggleLater(later) == true)
        store.setGrokMainOnly(true)
        let saved = defaults.data(forKey: "sessionHistory")
        var nudged = false
        store.onAttention = { _ in nudged = true }
        func wait(_ place: ChatHistory.Place = .sidebar) {
            let end = Date().addingTimeInterval(5)
            while store.searchingHistory(in: place), Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            precondition(!store.searchingHistory(in: place), "The background history search should finish")
        }
        store.setQuery("  ")
        precondition(!store.searchingHistory(in: .sidebar) && store.shownRows.map(\.id) == [live.id])
        store.setQuery("Harbor")
        store.setQuery("TIDES codex")
        wait()
        precondition(store.shownRows.map(\.id) == [old.id] && store.selectedID == old.id &&
                     store.shownRows[0].shortState == "History" && store.session(id: old.id)?.route == old.route &&
                     store.removeTarget(allowSelection: true) == nil, "A historical match should open without Inbox actions")
        store.setQuery("harbor")
        store.searchHistory("maps", in: .board)
        store.searchHistory("charts", in: .cockpit)
        wait()
        wait(.board)
        wait(.cockpit)
        precondition(store.historyMatches(in: .board).map(\.id) == [other.id] &&
                     store.historyMatches(in: .cockpit).map(\.id) == [old.id])
        store.searchHistory(nil, in: .board)
        store.searchHistory(nil, in: .cockpit)
        precondition(store.shownRows.map(\.id) == [later.id, live.id, archived.id, old.id, other.id],
                     "Existing rows keep their order. History follows once per chat, best title match first")
        precondition(!nudged && store.attentionCount == 0 && store.workingCount == 1 && store.inboxCount == 1 &&
                     store.cockpitRows.map(\.id) == [live.id] && store.foundCount(for: .codex) == 1 &&
                     defaults.data(forKey: "sessionHistory") == saved, "Searching must leave live and saved state alone")
        store.setFilter(.later)
        precondition(store.shownRows.map(\.id) == [later.id] && store.session(id: old.id) == nil)
        store.setFilter(.archive)
        precondition(store.shownRows.map(\.id) == [archived.id])
        store.setFilter(.favorites)
        precondition(store.shownRows.isEmpty)
        store.setQuery(nil)
        store.setFilter(.all)
        store.openPalette()
        store.typeInPalette("charts")
        wait()
        precondition(store.selectedPaletteEntry?.action == .chat(old.id) && store.selectedPaletteEntry?.section == "History")
        defaults.set(false, forKey: Source.codex.enabledKey)
        store.refreshPreferences()
        wait()
        precondition(store.paletteEntries.isEmpty && store.session(id: old.id) == nil)
        defaults.set(true, forKey: Source.codex.enabledKey)
        store.refreshPreferences()
        store.closePalette()
        store.setShowsAutomationRuns(true)
        store.setQuery("schedule")
        wait()
        precondition(store.shownRows.map(\.id) == [automation.id])
        store.setShowsAutomationRuns(false)
        wait()
        precondition(store.shownRows.isEmpty)
        store.setQuery("winds")
        wait()
        precondition(store.shownRows.isEmpty)
        store.setGrokMainOnly(false)
        wait()
        precondition(store.selectedID == grok.id)
        store.setGrokMainOnly(true)
        wait()
        precondition(store.shownRows.isEmpty && store.selectedID == nil)
        store.setQuery("charts")
        wait()
        precondition(store.togglePin(old) == true && store.shownRows.map(\.id) == [old.id])
        store.setQuery(nil)
        precondition(store.favoriteRows.map(\.id) == [old.id] && store.shownRows.map(\.id) == [live.id])
        precondition(store.togglePin(old) == false)
        let reloaded = SessionStore(defaults: defaults)
        reloaded.ingest([live, later, archived, old], now: now)
        precondition(!reloaded.isPinned(old.id) && reloaded.favoriteRows.isEmpty,
                     "A removed favorite should stay removed when its chat reappears after relaunch")
        store.setQuery("maps")
        wait()
        precondition(store.shownRows.first?.isHistorical == true)
        let resumed = sample(other.id, .cursor, other.title, .working, now)
        store.ingest([live, later, archived, resumed])
        precondition(store.shownRows.count == 1 && store.shownRows.first?.isHistorical == false &&
                     store.session(id: other.id)?.status == .working, "A live scan replaces the history match in place")
        print("Chat history checks passed for all five apps, search scope, ordering, selection and isolation.")
    }

    private static func checkArchive(now: Date) {
        let suite = "side-eye.archive-self-test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("Missing test preferences") }
        defer { discard(defaults, suite: suite) }

        let legacy = sample("legacy", .codex, "Legacy archive", .ready, now)
        let older = now.addingTimeInterval(-60).timeIntervalSinceReferenceDate
        let oldHistory: [String: Any] = ["dismissed": [legacy.id: older, "missing": older], "seen": [:], "links": []]
        defaults.set(try! JSONSerialization.data(withJSONObject: oldHistory), forKey: "sessionHistory")
        let store = SessionStore(defaults: defaults)
        precondition(store.count(for: .archive) == 0 && store.missingArchiveCount == 2)

        let active = (1...20).map { position in
            sample("active-\(position)", .codex, "Archive result \(position)", .ready, now,
                   stateSummary: "The live summary must not be saved.")
        }
        store.ingest(active + [legacy], now: now)
        precondition(store.count(for: .archive) == 1 && store.missingArchiveCount == 1)
        precondition(store.toggleLater(active[0]) == true)
        for session in active { store.hide(session) }
        precondition(store.rows.isEmpty && store.count(for: .later) == 0 && store.count(for: .archive) == 21)
        precondition(store.attentionCount == 0 && store.nextAttention() == nil && !store.isAttentionPending(for: legacy))

        store.setFilter(.archive)
        precondition(store.shownRows.last?.needsReview == true && store.session(in: 21)?.id == legacy.id)
        precondition(store.nextActionID == nil && store.removeTarget(allowSelection: true) == nil)
        store.hide(legacy)
        precondition(store.shownRows.last?.id == legacy.id, "Archiving again must not change archive order")
        precondition(store.undoHide() && store.rows.first?.id == active.last?.id)

        let reloaded = SessionStore(defaults: defaults)
        reloaded.ingest([], now: now)
        reloaded.setFilter(.archive)
        precondition(reloaded.missingArchiveCount == 1 && reloaded.shownRows.count == 20)
        precondition(reloaded.session(id: legacy.id)?.route == legacy.route)
        guard let restored = reloaded.session(id: active[0].id) else { preconditionFailure("Missing archived route") }
        precondition(restored.status == .unknown && restored.stateSummary == nil && restored.route == active[0].route)
        precondition(reloaded.restoreArchived(restored) && reloaded.count(for: .later) == 1)
        precondition(reloaded.count(for: .all) == 0 && reloaded.count(for: .archive) == 19)

        let bounded = SessionStore(defaults: nil)
        let many = (1...(SessionStore.maxArchived + 10)).map { index in
            sample("cap-\(index)", .codex, "Archived \(index)", .ready, now.addingTimeInterval(Double(index)))
        }
        bounded.ingest(many, now: now)
        bounded.hide(many)
        precondition(bounded.count(for: .archive) == SessionStore.maxArchived,
                     "Archive history should stay bounded at \(SessionStore.maxArchived) entries")
        bounded.ingest([], now: now.addingTimeInterval(95 * 86_400))
        precondition(bounded.count(for: .archive) == 0, "Archived entries older than 90 days should expire")

        // A chat that falls out of a full Archive is forgotten. Its saved copy must not stay behind, where
        // it would count as a chat its app stopped reporting and come back as an idle one.
        let full = SessionStore(defaults: nil)
        let first = sample("cap-first", .codex, "Archived first of all", .ready, now)
        full.ingest([first], now: now)
        full.hide(first)
        full.ingest([], now: now.addingTimeInterval(3_600))
        full.ingest([], now: now.addingTimeInterval(7_200))
        precondition(full.count(for: .archive) == 1 && full.rows.isEmpty)
        let newer = (1...SessionStore.maxArchived).map { index in
            sample("cap-newer-\(index)", .codex, "Archived later \(index)", .ready, now.addingTimeInterval(7_200))
        }
        full.ingest(newer, now: now.addingTimeInterval(7_200))
        full.hide(newer)
        full.ingest([], now: now.addingTimeInterval(10_800))
        full.ingest([], now: now.addingTimeInterval(14_400))
        precondition(full.count(for: .archive) == SessionStore.maxArchived && full.session(id: first.id) == nil,
                     "The oldest archived chat should leave a full Archive")
        precondition(full.rows.isEmpty && full.count(for: .later) == 0,
                     "A chat dropped from the Archive must not come back as an idle chat")
        full.setQuery("first of all")
        precondition(full.shownRows.isEmpty, "Search must not find a chat the Archive has dropped")
    }

    /// Processor time this process has used so far, in seconds.
    private static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    /// The share of one core Side Eye uses while nothing happens to it: the quietest of three short
    /// stretches, so that a pointer passing over the window does not count. A mark that turned by
    /// redrawing the window on every screen refresh used a fifth of a core here, sidebar open or closed.
    @MainActor private static func idleShare() async -> Double {
        var quietest = Double.infinity
        for _ in 0..<3 {
            let before = processorSeconds()
            let start = Date()
            try? await Task.sleep(for: .milliseconds(600))
            quietest = min(quietest, (processorSeconds() - before) / Date().timeIntervalSince(start))
        }
        return quietest
    }

    /// Projects as a model might name them, for the cockpit check: no model runs and nothing is saved.
    @MainActor static func sampleProjects() -> ProjectSorter {
        ProjectSorter(file: nil, isAvailable: { true }, ask: { hints, _ in
            try? await Task.sleep(for: .milliseconds(30))
            var answers: [String: String] = [:]
            for (index, hint) in hints.enumerated() {
                let text = ((hint.folder ?? "") + " " + hint.title).lowercased()
                answers[String(index + 1)] = text.contains("doppelganger-web") ? "Doppelganger Web"
                    : text.contains("doppelganger") || text.contains("auth") ? "Doppelganger"
                    : text.contains("rocky") ? "Rocky" : text.contains("side-eye") ? "Side Eye" : "Other"
            }
            return answers
        })
    }

    /// Briefs as Codex might write them, for the cockpit check: Codex never runs and nothing is saved.
    @MainActor static func sampleBriefs() -> CodexBriefs {
        let defaults = UserDefaults(suiteName: "side-eye.brief-self-test.\(UUID().uuidString)")
        defaults?.set(true, forKey: CodexBriefs.preferenceKey)
        return CodexBriefs(file: nil, defaults: defaults, ask: { request in
            try? await Task.sleep(for: .milliseconds(40))
            switch request.session.id {
            case "billing":
                return .brief(.init(
                    headline: "Awaiting approval for migration 0042",
                    story: "You asked Claude why EUR invoices with a discount came out a cent off. It found the amount was rounded twice, once per line item and again on the total, moved rounding to the total only, and wrote migration 0042 to recompute stored totals.",
                    now: "Claude is paused before running migration 0042 against the staging database.",
                    so_what: "Approve the staging migration to correct the totals.", topic: "Invoice rounding",
                    notes: sampleNotes("billing")))
            case "onboarding":
                return .brief(.init(
                    headline: "Two welcome messages still need a decision",
                    story: "Codex rewrote the onboarding screens with the shorter copy from the doc and kept the layout as it was.",
                    now: "The agent has finished its turn.",
                    so_what: "Choose the shorter or longer greeting for each screen.", topic: "Welcome screen copy",
                    notes: sampleNotes("onboarding")))
            case "graph":
                return .brief(.init(
                    headline: "People and topics render, links still missing",
                    story: "The graph lays out people and topics from the world model.",
                    now: "The links between topics still need to be drawn.",
                    so_what: "Check the layout before adding connections.", topic: "World model graph",
                    notes: sampleNotes("graph")))
            default:
                let line = request.session.stateSummary ?? "Nothing new since the last turn."
                return .brief(.init(headline: String(line.prefix(60)), story: line, now: line,
                                    so_what: "Nothing for you to do.", notes: sampleNotes(request.session.id)))
            }
        })
    }

    /// Notes as Codex might write them. Chats without any here show what Zoom does with an older brief.
    nonisolated private static func sampleNotes(_ id: String) -> ChatNotes? {
        typealias Row = ChatNotes.Picture.Row
        switch id {
        case "billing":
            return ChatNotes(
                verdict: "Migration ready, needs your go", line: "It rewrites the stored totals of every discounted invoice", key: "stored totals",
                reach: .made,
                done: [.init(head: "Found the cause", detail: "Discounted invoices were rounded once per line and again on the total."),
                       .init(head: "Moved the rounding", detail: "Only the total is rounded now, and the invoice tests cover it.")],
                watch: [.init(head: "Approve the migration", detail: "Claude waits before it runs the rounding migration on the staging database.", stuck: true),
                        .init(head: "No way back yet", detail: "The old totals are not saved before they are rewritten.", stuck: false)],
                picture: .init(kind: .checks, title: "Rounding fix", unit: "", rows: [
                    Row(label: "Rounding moved", ok: true), Row(label: "Migration written", ok: true), Row(label: "Run on staging", ok: false)]),
                answers: ["Run it on staging", "Save old totals first"])
        case "onboarding":
            return ChatNotes(
                verdict: "Copy is in, two strings open", line: "Both greetings still have a shorter and a longer version", key: "Both greetings",
                reach: .pushed,
                done: [.init(head: "Shorter copy", detail: "Every welcome screen uses the text from the doc, with the layout as it was.")],
                watch: [.init(head: "Pick two greetings", detail: "The first and the last screen each have two versions.", stuck: true)],
                answers: ["Use the shorter ones", "Use the longer ones"])
        case "graph":
            return ChatNotes(
                verdict: "People and topics show, links don’t", line: "Topics are not connected to each other yet", key: "not connected",
                reach: .made,
                done: [.init(head: "People and topics", detail: "Both render from the world model and can be moved.")],
                watch: [.init(head: "Links between topics", detail: "The edges are missing, so the graph shows no relations.", stuck: false)],
                picture: .init(kind: .checks, title: "Graph view", unit: "", rows: [
                    Row(label: "People", ok: true), Row(label: "Topics", ok: true), Row(label: "Links between topics", ok: false)]))
        case "usage":
            return ChatNotes(verdict: "Antigravity quotas are live", line: "They show what is used, with reset times", key: "", reach: .live,
                             done: [.init(head: "Usage tab", detail: "Antigravity sits next to the other apps, with the time each quota resets.")])
        case "search":
            return ChatNotes(
                verdict: "Search answers in 120 ms", line: "The new index is not built on the server yet", key: "not built", reach: .pushed,
                done: [.init(head: "New index", detail: "Queries read one index and no longer scan every page.")],
                watch: [.init(head: "Build the index first", detail: "Without it the old, slow path still runs on the server.", stuck: false)],
                picture: .init(kind: .compare, title: "Time to answer", unit: "ms", rows: [Row(label: "Before", value: 900), Row(label: "Now", value: 120)]))
        case "import":
            return ChatNotes(
                verdict: "274 contacts have no email", line: "The import stopped there and moved the other 1,626", key: "stopped", reach: .made,
                done: [.init(head: "Contacts moved", detail: "1,626 of 1,900 contacts are in, without duplicates.")],
                watch: [.init(head: "Contacts without an email", detail: "Rocky matches people by email, so these 274 need a rule.", stuck: true)],
                picture: .init(kind: .compare, title: "Contacts", unit: "", rows: [
                    Row(label: "Moved", value: 1_626, of: 1_900), Row(label: "Without an email", value: 274, of: 1_900)]),
                answers: ["Skip them", "Match by name"])
        case "names":
            return ChatNotes(verdict: "Three names to consider", line: "None of them was checked for a free domain", key: "free domain", reach: .nothing,
                             done: [.init(head: "Shortlist", detail: "Three short names that read well next to Rocky.")],
                             watch: [.init(head: "Domains", detail: "Nobody looked up whether they are free.", stuck: false)])
        default:
            return nil
        }
    }

    /// More chats for Zoom's check, so its list is longer than the window.
    static func zoomFixtures(now: Date) -> [Session] {
        func chat(_ id: String, _ source: Source, _ title: String, _ folder: String, ago: TimeInterval, _ summary: String) -> Session {
            Session(id: id, source: source, title: title, detail: folder, status: .ready, updatedAt: now.addingTimeInterval(-ago),
                    route: .url("https://example.com"), activityID: id + "-1", completedAt: now.addingTimeInterval(-ago), stateSummary: summary)
        }
        return [
            chat("search", .codex, "Search speed", "doppelganger-web", ago: 1_200, "Search answers in 120 ms, down from 900 ms, on a pushed branch."),
            chat("import", .claude, "Contact import", "Terminal  ·  rocky", ago: 1_500, "1,626 of 1,900 contacts moved; 274 have no email and wait for a rule."),
            chat("names", .grok, "Product names", "", ago: 1_800, "Three names are left on the shortlist."),
            chat("flaky", .codex, "Flaky tests", "doppelganger-api", ago: 2_100, "The login test waits for the page now and passed ten times in a row."),
            chat("export", .claude, "Export layout", "Terminal  ·  doppelganger-web", ago: 2_400, "The export keeps its columns on narrow pages."),
            chat("keys", .codex, "Shortcut conflicts", "side-eye", ago: 2_700, "Two shortcuts that other apps use were moved."),
            chat("icons", .cursor, "Icon set", "side-eye", ago: 3_000, "The new icons replace all of the old ones."),
            chat("digestmail", .codex, "Morning digest", "rocky", ago: 3_300, "The digest goes out at seven and skips empty days."),
        ]
    }

    /// `--cockpit-check`: opens the cockpit on sample chats from several repos, drives it with keys, and
    /// draws it into SIDE_EYE_PREVIEW_DIRECTORY when that is set.
    /// The chats the cockpit and board checks show: one of each state, across apps and projects.
    static func cockpitFixtures(now: Date) -> [Session] {
        func chat(_ id: String, _ source: Source, _ title: String, _ detail: String, _ status: SessionStatus,
                  ago: TimeInterval, _ summary: String? = nil) -> Session {
            Session(id: id, source: source, title: title, detail: detail, status: status,
                    updatedAt: now.addingTimeInterval(-ago), route: .url("https://example.com"),
                    activityID: id + "-1", completedAt: status == .ready ? now.addingTimeInterval(-ago) : nil,
                    stateSummary: summary)
        }
        let fixtures = [
            chat("billing", .claude, "Fix invoice rounding", "Terminal  ·  doppelganger-api", .needsInput, ago: 120,
                 "Claude wants approval to run the rounding migration against the staging database."),
            chat("onboarding", .codex, "Onboarding copy pass", "doppelganger-web", .ready, ago: 300,
                 "The welcome screens now use the shorter copy; two strings still need a decision."),
            chat("pill", .claude, "Rail pill drag snapping", "Desktop  ·  side-eye", .working, ago: 40,
                 "Claude is tuning the spring so the pill settles on the nearest saved height."),
            chat("usage", .codex, "Usage tab for Antigravity", "side-eye", .ready, ago: 3_600,
                 "Antigravity quotas show as used, not left, with reset times."),
            chat("auth", .cursor, "Refactor auth middleware", "", .working, ago: 20,
                 "The agent is moving token checks into one middleware and updating the tests."),
            chat("graph", .antigravity, "World model graph view", "rocky", .ready, ago: 900,
                 "The graph view renders people and topics; edges between topics are still missing."),
            chat("sync", .claude, "Gmail sync backfill", "Terminal  ·  rocky", .working, ago: 10,
                 "Claude is backfilling 90 days of mail in batches of 500."),
            chat("limits", .codex, "Rate limit notes", "rocky", .idle, ago: 7_200),
            chat("digest", .grok, "Weekly research digest", "", .idle, ago: 5_400,
                 "The digest covers three papers on long-context retrieval."),
        ]
        return fixtures
    }

    static func checkCockpitWindow(_ cockpit: CockpitController, store: SessionStore) {
        let now = Date()
        let fixtures = cockpitFixtures(now: now)
        store.ingest(fixtures)
        if let usage = fixtures.first(where: { $0.id == "usage" }) { store.markRead(usage) }
        var opened: [String] = []
        cockpit.onOpen = { opened.append($0.id) }
        cockpit.onHide = { store.hide($0) }
        cockpit.onUndo = { _ = store.undoHide() }
        cockpit.closesWhenLeft = false
        let previewDirectory = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_DIRECTORY"].map {
            URL(fileURLWithPath: $0)
        }
        if let previewDirectory {
            try? FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        }

        Task {
            let first = cockpit.showMeasured()
            precondition(cockpit.isShowing)
            if let visible = NSScreen.main?.visibleFrame {
                precondition(cockpit.frame.width >= min(720, visible.width / 2) - 20, "The cockpit should take half the screen")
            }
            // It opens on what needs you.
            precondition(cockpit.model.selectedID == "billing", "\(String(describing: cockpit.model.selectedID))")
            precondition(cockpit.model.grouping == .project)
            // The sample model sorts the chats into projects in the background.
            for _ in 0..<40 where cockpit.projects.isSorting || cockpit.projects.memory.chats.isEmpty {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let repos = cockpit.orderedRows.map(\.id)
            precondition(repos.count == fixtures.count, "Every current chat should be listed: \(repos)")
            precondition(cockpit.sectionTitles == ["Doppelganger", "Rocky", "Side Eye", "Grok Bot"],
                         "Projects should span folders and apps: \(cockpit.sectionTitles)")
            precondition(repos == ["billing", "onboarding", "auth", "graph", "sync", "limits", "pill", "usage", "digest"],
                         "The Cursor chat should join its project, an unsorted chat follow by app: \(repos)")
            // Opening asks for a brief of every chat; the selected one comes first.
            for _ in 0..<40 where cockpit.briefs.brief(for: "billing") == nil || !cockpit.briefs.updating.isEmpty {
                try? await Task.sleep(for: .milliseconds(50))
            }
            precondition(cockpit.briefs.brief(for: "billing")?.headline.contains("migration 0042") == true,
                         "The selected chat should get a brief")
            precondition(cockpit.briefs.isCurrent(fixtures[0]), "The brief should be for the chat's latest turn")
            cockpit.model.store(SessionEvidence(
                latestRequest: "Invoices for EUR accounts are a cent off when a discount applies. Find where the rounding happens and fix it, with a migration for the stored totals.",
                latestOutcome: nil,
                pendingAction: "Approve running migration 0042_round_invoice_totals against staging.",
                activityContext: "Claude’s latest in-progress message: The rounding happens twice, once in the line items and once in the total. I moved it to the total only and wrote a migration that recomputes stored totals."),
                key: CockpitModel.evidenceKey(fixtures[0]), for: "billing")
            try? await Task.sleep(for: .milliseconds(300))
            if let previewDirectory { cockpit.render(to: previewDirectory.appendingPathComponent("cockpit-project.png")) }
            // Its key hints are wider than half a small screen; they must not push it past the screen's edge.
            if let screen = NSScreen.screens.first(where: { $0.frame.intersects(cockpit.frame) }) {
                precondition(screen.visibleFrame.contains(cockpit.frame),
                             "The cockpit should stay on screen: \(cockpit.frame) in \(screen.visibleFrame)")
            }

            cockpit.sendTestKey("j", code: 38)
            precondition(cockpit.model.selectedID == repos[1], "J should move down")
            cockpit.sendTestKey("\u{f700}", code: 126)
            precondition(cockpit.model.selectedID == "billing", "↑ should move up")
            cockpit.sendTestKey("\u{f701}", code: 125, flags: .option)
            let secondGroup = cockpit.model.selectedID
            precondition(secondGroup == "graph", "⌥↓ should reach the next project")

            cockpit.sendTestKey("g", code: 5)
            precondition(cockpit.model.grouping == .status && cockpit.model.selectedID == secondGroup,
                         "G should regroup and keep the selection")
            try? await Task.sleep(for: .milliseconds(200))
            if let previewDirectory { cockpit.render(to: previewDirectory.appendingPathComponent("cockpit-status.png")) }
            cockpit.sendTestKey("\t", code: 48)
            precondition(cockpit.model.grouping == .app, "Tab should regroup too")
            cockpit.sendTestKey("G", code: 5, flags: .shift)
            cockpit.sendTestKey("G", code: 5, flags: .shift)
            precondition(cockpit.model.grouping == .project, "⇧G should go back")

            cockpit.sendTestKey("/", code: 44)
            for (character, code) in [("r", 15), ("o", 31), ("c", 8), ("k", 40), ("y", 16)] as [(String, UInt16)] {
                cockpit.sendTestKey(character, code: code)
            }
            precondition(cockpit.model.query == "rocky", "Letters should type into the search")
            precondition(Set(cockpit.orderedRows.map(\.id)) == ["graph", "sync", "limits"], "\(cockpit.orderedRows.map(\.id))")
            precondition(cockpit.orderedRows.contains { $0.id == cockpit.model.selectedID }, "A match should be selected")
            if let previewDirectory { cockpit.render(to: previewDirectory.appendingPathComponent("cockpit-search.png")) }
            cockpit.sendTestKey("\u{1b}", code: 53)
            precondition(cockpit.model.query == nil && cockpit.isShowing, "Esc should first leave the search")

            cockpit.sendTestKey("1", code: 18)
            precondition(opened == ["billing"], "1 should open the first row: \(opened)")
            cockpit.sendTestKey("\u{f701}", code: 125)
            let archived = cockpit.model.selectedID
            cockpit.sendTestKey("e", code: 14)
            try? await Task.sleep(for: .milliseconds(100))
            precondition(!cockpit.orderedRows.contains { $0.id == archived }, "E should archive the selected chat")
            precondition(cockpit.model.selectedID != nil, "Archiving should select the next chat")
            cockpit.sendTestKey("z", code: 6)
            try? await Task.sleep(for: .milliseconds(100))
            precondition(cockpit.orderedRows.contains { $0.id == archived }, "Z should undo")

            store.chatHistory = sampleHistory()
            cockpit.sendTestKey("/", code: 44)
            cockpit.sendTestKey("harbor", code: 4)
            await waitForHistory(store, in: .cockpit)
            precondition(cockpit.sectionTitles == ["History"] && cockpit.orderedRows.map(\.id) == ["harbor", "tide"])
            precondition(cockpit.model.selectedID == "harbor" && cockpit.briefs.brief(for: "harbor") == nil)
            if let previewDirectory { cockpit.render(to: previewDirectory.appendingPathComponent("cockpit-history.png")) }
            cockpit.sendTestKey("\r", code: 36)
            precondition(opened.last == "harbor")
            cockpit.sendTestKey("\u{1b}", code: 53)
            precondition(cockpit.orderedRows.count == fixtures.count && cockpit.model.selectedID != "harbor")
            cockpit.sendTestKey("\u{1b}", code: 53)
            precondition(!cockpit.isShowing, "Esc should close the cockpit")
            var reopenings: [Duration] = []
            for _ in 0..<5 {
                reopenings.append(cockpit.showMeasured())
                cockpit.close()
            }
            let median = reopenings.sorted()[reopenings.count / 2]
            print("Cockpit checks passed. First open \(first.formatted(.units(allowed: [.milliseconds]))), " +
                  "reopen median \(median.formatted(.units(allowed: [.milliseconds]))).")
            NSApp.terminate(nil)
        }
    }

    /// The board: a column per state, arrows across and down the columns, and a Dock icon only while open.
    static func checkBoardWindow(_ board: BoardController, store: SessionStore) {
        let fixtures = cockpitFixtures(now: Date())
        store.ingest(fixtures)
        if let usage = fixtures.first(where: { $0.id == "usage" }) { store.markRead(usage) }
        var opened: [String] = []
        board.onOpen = { opened.append($0.id) }
        board.onHide = { store.hide($0) }
        board.onUndo = { _ = store.undoHide() }
        let previewDirectory = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_DIRECTORY"].map {
            URL(fileURLWithPath: $0)
        }
        if let previewDirectory {
            try? FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        }

        Task {
            precondition(NSApp.activationPolicy() == .accessory, "Side Eye starts as a menu-bar app")
            precondition(board.board.mode == .zoom, "With briefs on, the board opens in Zoom")
            board.board.mode = .columns
            board.show(activate: false)
            precondition(board.isShowing && NSApp.activationPolicy() == .regular,
                         "The open board should give Side Eye a Dock icon")
            let lanes = board.lanes.map { $0.rows.map(\.id) }
            precondition(lanes.map(Set.init) == [Set(["sync", "auth", "pill"]), ["billing"], ["onboarding", "graph", "usage"], ["digest", "limits"]],
                         "Each chat should sit in its state's column: \(lanes)")
            precondition(board.model.selectedID == "billing", "The board should open on what needs you")
            for _ in 0..<60 where board.briefs.brief(for: "billing") == nil || !board.briefs.updating.isEmpty {
                try? await Task.sleep(for: .milliseconds(50))
            }
            precondition(board.briefs.brief(for: "billing") != nil, "The open board should brief its chats")
            let billing = board.lanes[1].rows[0]
            precondition(board.cardCopy(for: billing).title == "Invoice rounding")
            precondition(board.paletteItems("migration 0042").contains { $0.id == "chat:billing" })
            board.board.filter = "migration 0042"
            precondition(board.visibleLanes.flatMap(\.rows).map(\.id) == ["billing"])
            board.board.filter = nil
            let stale = Session(id: billing.id, source: .claude, title: "Shipping", status: .working,
                                updatedAt: Date(), route: billing.session.route, activityID: "new-turn")
            let copy = board.cardCopy(for: SessionRow(session: stale, needsReview: false))
            precondition(copy.title == stale.title && copy.update == nil, "Prior-turn briefs belong in detail only")

            board.sendTestKey("\u{f703}", code: 124)
            precondition(board.model.selectedID == "onboarding", "→ should reach the next column")
            board.sendTestKey("\u{f701}", code: 125)
            precondition(board.model.selectedID == "graph", "↓ should move down the column")
            board.sendTestKey("\u{f702}", code: 123)
            precondition(board.model.selectedID == "billing", "← should keep about the same height")
            let working = board.lanes[0].rows.map(\.id)
            board.sendTestKey("\u{f702}", code: 123)
            precondition(board.model.selectedID == working.first, "← should reach the first column")
            board.sendTestKey("\u{f702}", code: 123)
            precondition(board.model.selectedID == working.first, "← should stop at the first column")
            board.sendTestKey("j", code: 38)
            let second = working[1], third = working[2]
            precondition(board.model.selectedID == second, "J should move down in project order")

            board.sendTestKey("\r", code: 36)
            precondition(opened == [second], "Return should open the selected chat: \(opened)")
            precondition(board.isShowing, "Opening a chat should leave the board open")
            board.sendTestKey("e", code: 14)
            try? await Task.sleep(for: .milliseconds(150))
            precondition(!board.lanes[0].rows.contains { $0.id == second }, "E should archive the selected chat")
            precondition(board.model.selectedID == third, "Archiving should select the card that took its place")
            board.sendTestKey("z", code: 6)
            try? await Task.sleep(for: .milliseconds(150))
            precondition(board.lanes[0].rows.contains { $0.id == second }, "Z should undo")

            // Keys that arrive through the app, as typing does: ⌘K reaches the board before the menus, ⌘W
            // the menus.
            if board.sendThroughApp("k", code: 40, flags: .command) {
                precondition(board.board.palette != nil, "⌘K through the app should open the palette")
                _ = board.sendThroughApp("\u{1b}", code: 53)
                precondition(board.board.palette == nil, "Esc through the app should close the palette")
                _ = board.sendThroughApp("?", code: 44, flags: .shift)
                precondition(board.board.showsHelp, "? through the app should open the shortcuts")
                _ = board.sendThroughApp("\u{1b}", code: 53)
                precondition(!board.board.showsHelp)
                print("Keys through the app reached the board.")
            } else {
                print("The board was not the key window; keys through the app were not checked.")
            }

            // X and ⇧↑ select; ⌘K, a few letters and Return archive the selection at once.
            board.focus(board.lanes[0].rows[2].id)
            let lastTwo = Set(board.lanes[0].rows.suffix(2).map(\.id))
            board.sendTestKey("x", code: 7)
            board.sendTestKey("\u{f700}", code: 126, flags: .shift)
            precondition(board.board.marked == lastTwo && board.model.selectedID == board.lanes[0].rows[1].id,
                         "X and ⇧↑ should select: \(board.board.marked)")
            board.sendTestKey("k", code: 40, flags: .command)
            precondition(board.board.palette != nil, "⌘K should open the palette")
            for (character, code) in [("a", 0), ("r", 15), ("c", 8), ("h", 4)] as [(String, UInt16)] {
                board.sendTestKey(character, code: code)
            }
            let first = board.paletteItems(board.board.palette?.query ?? "").first
            precondition(first == .action(.archive, title: "Archive 2 chats"), "\(String(describing: first))")
            try? await Task.sleep(for: .milliseconds(200))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-palette.png")) }
            board.sendTestKey("\r", code: 36)
            try? await Task.sleep(for: .milliseconds(150))
            precondition(board.board.palette == nil && board.lanes[0].rows.map(\.id) == Array(working.prefix(1)) && board.board.marked.isEmpty,
                         "Running Archive should archive both: \(board.lanes[0].rows.map(\.id))")
            board.sendTestKey("z", code: 6, flags: .command)
            try? await Task.sleep(for: .milliseconds(150))
            precondition(board.lanes[0].rows.count == 3, "⌘Z should bring both back")

            // The palette finds chats too, and goes to them.
            board.sendTestKey("k", code: 40, flags: .command)
            for (character, code) in [("d", 2), ("i", 34), ("g", 5), ("e", 14), ("s", 1)] as [(String, UInt16)] {
                board.sendTestKey(character, code: code)
            }
            let items = board.paletteItems("diges")
            guard let chat = items.firstIndex(where: { $0.id == "chat:digest" }) else {
                preconditionFailure("The palette should find the digest chat: \(items.map(\.id))")
            }
            board.board.palette?.index = chat
            board.sendTestKey("\r", code: 36)
            precondition(board.model.selectedID == "digest", "Return on a chat should go to it")

            // G then a letter goes to a column; N walks what needs you.
            board.sendTestKey("g", code: 5)
            precondition(board.board.chord == "g")
            try? await Task.sleep(for: .milliseconds(150))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-chord.png")) }
            board.sendTestKey("w", code: 13)
            precondition(board.model.selectedID == board.lanes[0].rows.first?.id && board.board.chord == nil,
                         "G W should go to Working")
            var walked: [String] = []
            for _ in 0..<4 {
                board.sendTestKey("n", code: 45)
                walked.append(board.model.selectedID ?? "")
            }
            precondition(walked == ["billing", "onboarding", "graph", "billing"], "N should walk what needs you: \(walked)")
            board.sendTestKey("\u{f701}", code: 125, flags: .option)
            precondition(board.model.selectedID == "billing", "⌥↓ in a one-card column stays")

            // / filters every column as you type; Return keeps it, Esc clears it.
            board.sendTestKey("/", code: 44)
            for (character, code) in [("r", 15), ("o", 31), ("c", 8), ("k", 40), ("y", 16)] as [(String, UInt16)] {
                board.sendTestKey(character, code: code)
            }
            precondition(board.board.filter == "rocky" && board.board.typing)
            precondition(Set(board.visibleLanes.flatMap(\.rows).map(\.id)) == ["sync", "graph", "limits"],
                         "\(board.visibleLanes.flatMap(\.rows).map(\.id))")
            precondition(board.model.selectedID == "graph", "A filter should move the focus to the most urgent match")
            board.sendTestKey("\r", code: 36)
            precondition(!board.board.typing && board.board.filter == "rocky")
            board.sendTestKey("j", code: 38)
            precondition(board.model.selectedID == "graph", "J in a one-card column stays")
            board.sendTestKey("\u{1b}", code: 53)
            precondition(board.board.filter == nil, "Esc should clear the filter first")

            // Keyboard and palette change the project scope. All chat actions follow the cards on screen.
            let allProjectIDs = board.layout.projects.map(\.id)
            board.sendTestKey("]", code: 30)
            precondition(board.board.projectID == allProjectIDs.first, "] should open the first project")
            board.sendTestKey("[", code: 33)
            precondition(board.board.projectID == nil, "[ should go back to All projects")
            let rocky = board.paletteItems("rocky").first { if case .project(_, "Rocky") = $0 { return true }; return false }
            guard let rocky else { preconditionFailure("⌘K should find the Rocky project") }
            board.runPalette(rocky)
            precondition(Set(board.visibleLanes.flatMap(\.rows).map(\.id)) == ["sync", "graph", "limits"])
            board.sendTestKey("3", code: 20)
            precondition(board.model.selectedID == "graph", "3 should jump to Review in the current project")
            board.sendTestKey("a", code: 0, flags: .command)
            precondition(Set(board.targets.map(\.id)) == ["sync", "graph", "limits"], "Select all should stay inside the project")
            try? await Task.sleep(for: .milliseconds(200))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-project.png")) }
            board.sendTestKey("0", code: 29)
            precondition(board.board.projectID == nil && board.board.marked.isEmpty && board.model.selectedID == "graph",
                         "0 should show all projects, clear the bulk selection and keep the focused card")

            // ⇧4 hides Idle and shows it again; ⌘A selects every card on screen.
            board.sendTestKey("$", code: 21, flags: .shift)
            precondition(board.board.hidden == [.idle] && board.visibleLanes.count == 3)
            board.sendTestKey("$", code: 21, flags: .shift)
            precondition(board.board.hidden.isEmpty)
            board.sendTestKey("a", code: 0, flags: .command)
            precondition(board.board.marked.count == fixtures.count, "⌘A should select all: \(board.board.marked.count)")
            try? await Task.sleep(for: .milliseconds(200))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-selected.png")) }
            board.sendTestKey("\u{1b}", code: 53)
            precondition(board.board.marked.isEmpty && board.model.selectedID != nil, "Esc should clear the selection before the focus")

            // ? lists every shortcut; Space hides and shows the detail.
            board.sendTestKey("?", code: 44, flags: .shift)
            precondition(board.board.showsHelp)
            try? await Task.sleep(for: .milliseconds(200))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-help.png")) }
            board.sendTestKey("e", code: 14)
            precondition(board.board.showsHelp && board.lanes.flatMap(\.rows).count == fixtures.count,
                         "Keys under the sheet should do nothing")
            board.sendTestKey("\u{1b}", code: 53)
            precondition(!board.board.showsHelp)
            let peek = board.board.peek
            board.sendTestKey(" ", code: 49)
            precondition(board.board.peek != peek)
            board.sendTestKey(" ", code: 49)
            board.sendTestKey("g", code: 5)
            board.sendTestKey("r", code: 15)
            precondition(board.model.selectedID == "onboarding")

            try? await Task.sleep(for: .milliseconds(400))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board.png")) }
            board.sendTestKey("\u{1b}", code: 53)
            precondition(board.model.selectedID == nil && board.isShowing, "Esc should only clear the selection")
            try? await Task.sleep(for: .milliseconds(200))
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-unselected.png")) }

            store.chatHistory = sampleHistory()
            board.sendTestKey("k", code: 40, flags: .command)
            board.sendTestKey("harbor", code: 4)
            await waitForHistory(store, in: .board)
            precondition(board.paletteItems("harbor").map(\.id) == ["chat:harbor", "chat:tide"])
            if let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("board-history.png")) }
            board.sendTestKey("\r", code: 36)
            precondition(opened.last == "harbor" && board.board.palette == nil && board.model.selectedID == nil,
                         "A history match has no card to focus. Return should open it directly")

            await checkZoomWindow(board, store: store, previewDirectory: previewDirectory)

            board.close()
            precondition(!board.isShowing && NSApp.activationPolicy() == .accessory,
                         "Closing the board should take the Dock icon away again")
            print("Board checks passed.")
            NSApp.terminate(nil)
        }
    }

    /// Zoom: the same board as one list. Drives it with its keys and measures where the rows end up.
    private static func checkZoomWindow(_ board: BoardController, store: SessionStore, previewDirectory: URL?) async {
        let now = Date()
        let fixtures = cockpitFixtures(now: now) + zoomFixtures(now: now)
        store.ingest(fixtures)
        for id in ["usage", "keys", "icons"] { if let session = fixtures.first(where: { $0.id == id }) { store.markRead(session) } }
        var answered: [String] = []
        board.onAnswer = { answered.append($0 + "|" + $1.id) }
        func settle(_ name: String? = nil) async {
            try? await Task.sleep(for: .milliseconds(420))
            if let name, let previewDirectory { board.render(to: previewDirectory.appendingPathComponent("zoom-\(name).png")) }
        }
        func top(_ id: String) -> CGFloat { board.zoomFrames.rows[id]?.minY ?? .nan }
        func ids() -> [String] { board.zoomList().chats.map(\.id) }

        board.sendTestKey("v", code: 9)
        precondition(board.board.mode == .zoom, "V should switch to Zoom")
        for _ in 0..<120 where fixtures.contains(where: { !board.briefs.isCurrent($0) }) { try? await Task.sleep(for: .milliseconds(50)) }
        board.focus(ids()[0])
        await settle("verdicts")
        let list = board.zoomList()
        precondition(list.chats.count == fixtures.count && Set(list.chats.filter(\.needsYou).map(\.id)) == ["billing", "onboarding", "import"],
                     "\(list.chats.filter(\.needsYou).map(\.id))")
        precondition(list.chats.first { $0.id == "import" }?.verdict == "274 contacts have no email")
        precondition(list.chats.first { $0.id == "sync" }?.verdict.contains("90 days") == true, "Without notes a chat shows its summary")

        // ↓ and ↑ walk every chat in order, whatever its project.
        var walked = [ids()[0]]
        for _ in 1..<fixtures.count { board.sendTestKey("\u{f701}", code: 125); walked.append(board.model.selectedID ?? "") }
        precondition(walked == ids(), "↓ should walk the whole list: \(walked)")
        await settle()
        let last = board.zoomFrames.rows[walked.last!]!
        precondition(last.maxY <= board.zoomFrames.height + 1 && last.minY > 0, "The last chat should be in view: \(last)")

        // Space opens one chat all the way. The others stay as they are.
        board.focus("import")
        await settle()
        board.sendTestKey(" ", code: 49)
        precondition(board.board.depth(of: "import") == .all && board.board.depth(of: "graph") == .verdict)
        await settle("one-open")
        // ↓ takes the depth along, so you can read on.
        board.sendTestKey("j", code: 38)
        let next = board.model.selectedID!
        precondition(next != "import" && board.board.depth(of: next) == .all && board.board.depth(of: "import") == .verdict)
        board.sendTestKey("\u{1b}", code: 53)
        precondition(board.board.ownDepth.isEmpty && board.model.selectedID == next, "Esc should close what was opened")

        // → shows more of every chat and ← less. The row you are on holds its place meanwhile.
        board.focus("import")
        await settle()
        for (text, depth, name) in [("\u{f703}", ZoomDepth.line, "line"), ("\u{f703}", .all, "full"),
                                    ("\u{f702}", .line, nil), ("\u{f702}", .verdict, nil)] as [(String, ZoomDepth, String?)] {
            // Away from both ends, where there is room to hold it.
            let before = top("import"), scrolled = board.zoomFrames.rows[ZoomView.whole]!.minY
            board.sendTestKey(text, code: text == "\u{f703}" ? 124 : 123)
            precondition(board.board.depth == depth && ids().allSatisfy { board.board.depth(of: $0) == depth })
            await settle(name)
            let after = top("import"), whole = board.zoomFrames.rows[ZoomView.whole]!
            print("Zoom \(board.board.depth.title): the selected row went from \(Int(before)) to \(Int(after)) pt")
            let room = whole.minY < -1 && whole.maxY > board.zoomFrames.height + 1
            precondition(scrolled >= -8 || !room || abs(after - before) < 3, "The selected row should hold its place")
        }

        // ⇧N leaves what needs you, with its answers, and brings the rest back.
        func toggleWaiting() { board.sendTestKey("N", code: 45, flags: .shift) }
        toggleWaiting()
        precondition(Set(ids()) == ["billing", "onboarding", "import"], "⇧N should leave what needs you: \(ids())")
        precondition(board.statuses(board.layout).values.joined().count { $0 == .needsYou } == 3, "The counts are of every project")
        await settle("needs-you")
        // A click on a count does the same for any status, and on another one changes over to it.
        board.show(only: .working)
        precondition(!ids().isEmpty && board.zoomList().chats.allSatisfy { $0.status == .working })
        await settle("working")
        board.show(only: .working)
        precondition(ids().count == fixtures.count)

        // Dark, and in the smallest window: nothing may be wider than its place.
        board.setTestLook(size: nil, dark: true)
        board.setDepth(.line)
        await settle("dark")
        board.setTestLook(size: NSSize(width: 860, height: 520), dark: false)
        for depth in ZoomDepth.allCases {
            board.setDepth(depth)
            await settle(depth == .line ? "small" : nil)
            precondition(board.zoomFrames.rows.values.allSatisfy { $0.minX >= 0 && $0.maxX <= 860 - 168 },
                         "Rows should fit the smallest window")
        }
        board.setDepth(.verdict)
        board.setTestLook(size: nil, dark: false)
        await settle()

        // Numbers go to a project, and its heading comes to the top where the list is long enough.
        let projects = board.layout.projects
        for (index, code) in [18, 19, 20].enumerated() where index < projects.count {
            board.sendTestKey(String(index + 1), code: UInt16(code))
            precondition(board.zoomProject(board.layout)?.id == projects[index].id, "\(index + 1) should go to \(projects[index].title)")
        }
        await settle("project")
        board.sendTestKey("]", code: 30)
        precondition(board.zoomProject(board.layout)?.id == projects[3 % projects.count].id, "] should go to the next project")

        // Space opens a chat all the way; E archives it and opens the next one as far; Z brings it back.
        board.focus("search")
        board.sendTestKey(" ", code: 49)
        precondition(board.board.depth(of: "search") == .all)
        let place = ids().firstIndex(of: "search")!
        board.sendTestKey("e", code: 14)
        await settle()
        precondition(!ids().contains("search") && board.model.selectedID == ids()[min(place, ids().count - 1)]
                     && board.board.depth(of: board.model.selectedID!) == .all, "Archiving should go on to the next chat, as open")
        board.sendTestKey("z", code: 6)
        await settle()
        precondition(ids().contains("search"), "Z should bring it back")
        board.sendTestKey("\u{1b}", code: 53)

        // An answer leaves with its chat. / searches verdicts. ⌘K knows the list's commands.
        board.answer("Skip them", store.session(id: "import").map { SessionRow(session: $0, needsReview: true) }!)
        precondition(answered == ["Skip them|import"] && board.model.selectedID == "import")
        board.sendTestKey("/", code: 44)
        for character in "no email" { board.sendTestKey(String(character), code: 0) }
        precondition(ids() == ["import"], "/ should search the verdicts: \(ids())")
        await settle("filter")
        board.sendTestKey("\u{1b}", code: 53)
        precondition(board.paletteItems("show only").first == .action(.onlyWaiting, title: "Show only chats that need you"))
        precondition(board.paletteItems("more").contains(.action(.deeper, title: "More of every chat")))
        precondition(!board.paletteItems("idle").contains { if case .action(.toggleIdle, _) = $0 { return true }; return false })
        board.sendTestKey("?", code: 44, flags: .shift)
        await settle("help")
        board.sendTestKey("\u{1b}", code: 53)

        // N walks what waits for you first. V goes back to the columns with the same chat.
        board.focus(nil)
        var asked: [String] = []
        for _ in 0..<3 { board.sendTestKey("n", code: 45); asked.append(board.model.selectedID ?? "") }
        precondition(Set(asked) == ["billing", "onboarding", "import"], "N should walk what needs you first: \(asked)")
        let selected = board.model.selectedID
        board.sendTestKey("v", code: 9)
        precondition(board.board.mode == .columns && board.model.selectedID == selected)
        print("Zoom checks passed.")
    }

    static func checkOverlay(_ overlay: OverlayController, store: SessionStore, missing: [Shortcut]) {
        let now = Date()
        let previousDay = now.addingTimeInterval(-27 * 60 * 60)
        let fixtures = [
            sample("one", .codex, "Review sidebar navigation", .ready, now.addingTimeInterval(-45),
                   completedAt: now.addingTimeInterval(-45),
                   stateSummary: "The sidebar opens on hover and is ready for a final interaction check."),
            sample("two", .claude, "Update integration tests", .needsInput, now,
                   completedAt: now.addingTimeInterval(-180), stateSummary: "Claude is waiting for approval to run the integration tests."),
            sample("three", .cursor, "Fix export layout", .working, now.addingTimeInterval(-600), completedAt: previousDay,
                   stateSummary: "The cloud agent is adjusting export spacing and checking narrow layouts."),
            sample("four", .grok, "Research shortcuts", .idle, previousDay,
                   stateSummary: "The shortcut was tested successfully in full-screen windows."),
            sample("five", .claude, "Scratch notes", .unknown, .distantPast),
        ] + (6...16).map { position in
            if position == 6 {
                var read = sample("row-6", .codex, "Check deployment notes", .ready, previousDay,
                                  completedAt: previousDay)
                read.reviewedBySource = true
                return read
            }
            if position == 7 {
                return sample("row-7", .cursor, "Explore sidebar spacing", .idle, now.addingTimeInterval(-2_700))
            }
            if position == 8 {
                var review = sample("row-8", .antigravity, "Review the export changes", .working, previousDay)
                review.isAgentLaunched = true
                return review
            }
            let title = position == 13 ? "Check billing report" : "Session \(position)"
            // Working, so the keyboard checks have more than nine numbered rows in the Inbox.
            return sample("row-\(position)", .codex, title, .working, previousDay.addingTimeInterval(-Double(position)),
                          stateSummary: position == 13 ? "The draft lists three invoices still to reconcile." : nil)
        }
        store.ingest(fixtures)
        Task {
            let previewDirectory = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_DIRECTORY"].map {
                URL(fileURLWithPath: $0)
            }
            precondition(overlay.isEdgeVisible && !overlay.isShowing)
            overlay.followsPointer = false
            overlay.show(keyboard: false)
            precondition(overlay.isShowing && !store.keyboardMode)
            overlay.checkHoverArrowInput()
            overlay.close()
            try? await Task.sleep(for: .milliseconds(80))
            overlay.show(keyboard: true)
            try? await Task.sleep(for: .milliseconds(250))
            precondition(overlay.isShowing && store.keyboardMode && store.selectedID == "two")
            overlay.checkLayoutAndKeyInput()
            overlay.checkSidebarDensity()
            await overlay.checkPointerSelection()
            await overlay.checkMoreMenuOpens()
            await overlay.checkTabSwitchRedraw(previewDirectory: previewDirectory)
            overlay.checkArchiveKeys()
            store.chatHistory = sampleHistory()
            await overlay.checkHistoryKeys(previewDirectory: previewDirectory)
            store.chatHistory = nil
            precondition(!store.showsAllSummaries, "The default preview should show Compact")
            if let previewDirectory { overlay.renderPreview(in: previewDirectory) }
            // Chats are working in this list, so their marks are turning. Let the checks above finish
            // moving things first.
            try? await Task.sleep(for: .milliseconds(700))
            let openShare = await idleShare()
            precondition(openShare < 0.15,
                         "An open sidebar nobody touches used \(Int(openShare * 100))% of a core")
            overlay.close()
            precondition(!overlay.isShowing && !store.keyboardMode)
            try? await Task.sleep(for: .milliseconds(700))
            let closedShare = await idleShare()
            precondition(closedShare < 0.05,
                         "A closed sidebar used \(Int(closedShare * 100))% of a core while chats were working")
            print(String(format: "Idle cost with chats working: %.1f%% of a core open, %.1f%% closed.",
                         openShare * 100, closedShare * 100))
            overlay.followsPointer = true
            if CommandLine.arguments.contains("--pointer-check") {
                if let hovered = await overlay.checkPointer() {
                    precondition(hovered, "Native hover must reveal the sidebar, support arrow navigation and auto-dismiss")
                    print("Real pointer hover, arrow navigation, rapid reentry and dismiss passed.")
                } else {
                    print("Native pointer test could not post an event.")
                }
                if let dragged = await overlay.checkRailDrag() {
                    precondition(dragged, "Dragging the rail must move the edge handle along the display")
                    print("Real rail drag passed.")
                } else {
                    print("Native rail drag test could not post an event.")
                }
            }
            if CommandLine.arguments.contains("--pointer-check"),
               !missing.contains(.overlay), let toggled = await overlay.checkGlobalToggle() {
                precondition(toggled, "The global shortcut must focus the sidebar without activating Side Eye")
                print("Real global toggle passed.")
                if !missing.contains(.one) {
                    let filtered = await overlay.checkGlobalFilteredNumber()
                    precondition(filtered, "The global number shortcut must open the displayed filtered row")
                    print("Real global filtered number passed.")
                }
                if !missing.contains(.archive) {
                    let archived = await overlay.checkGlobalArchive()
                    precondition(archived, "The global archive shortcut must remove the selected Side Eye row")
                    precondition(store.undoHide(), "The archived fixture should be restorable")
                    print("Real global archive and undo passed.")
                }
                overlay.close()
                if !missing.contains(.jumpNumber) {
                    let picked = await overlay.checkGlobalNumberPicker()
                    precondition(picked, "The global number picker shortcut must open number entry")
                    print("Real global number picker passed.")
                    overlay.close()
                }
                if !missing.contains(.details) {
                    let toggledDetails = await overlay.checkGlobalDetailsToggle()
                    precondition(toggledDetails, "The global details shortcut must toggle summary layout")
                    print("Real global details toggle passed.")
                    overlay.close()
                }
            }
            if !UserDefaults.standard.bool(forKey: "muteNudges") {
                store.setFilter(.needsInput)
                var changed = fixtures
                let finishedAt = Date()
                changed[2] = sample("three", .cursor, "Fix export layout", .ready, finishedAt,
                                    activityID: "turn", completedAt: finishedAt)
                store.ingest(changed)
                precondition(overlay.isNudging && !overlay.isShowing,
                             "Completion should nudge with Needs you selected and the sidebar closed")
                precondition(store.rows.first?.id == "three" && !store.shownRows.contains { $0.id == "three" })
                var summary = changed[2]
                summary.stateSummary = "Export spacing is fixed and ready for a narrow-window check."
                store.applySummaries(from: [summary])
                precondition(overlay.nudgeShowsSummary(summary.stateSummary!),
                             "The visible completion nudge should pick up its summary")
                if let previewDirectory { overlay.renderPreview(in: previewDirectory) }
                overlay.clearAttentionNudge()
                summary.stateSummary = "The narrow-window check passed."
                store.applySummaries(from: [summary])
                precondition(!overlay.isNudging, "A late summary should leave a dismissed nudge closed")

                store.setFilter(.toReview)
                changed[2] = sample("three", .cursor, "Fix export layout", .needsInput, Date(),
                                    activityID: "approval", stateSummary: "Choose whether to update the mobile export layout too.")
                store.ingest(changed)
                precondition(!store.shownRows.contains { $0.id == "three" } && overlay.nudgeShowsSummary(changed[2].stateSummary!),
                             "An input nudge should show the decision with To review selected")
                if let previewDirectory { overlay.renderPreview(in: previewDirectory) }
                store.markRead(changed[2])
                precondition(!overlay.isNudging && store.rows.first { $0.id == "three" }?.statusLabel == "Needs you")
                store.setFilter(.all)

                let i = changed.firstIndex { $0.id == "row-8" }!
                var review = sample("row-8", .antigravity, changed[i].title, .ready, Date())
                review.isAgentLaunched = true
                changed[i] = review
                store.ingest(changed)
                precondition(!overlay.isNudging && store.shownRows.contains { $0.id == review.id && $0.needsReview })
                store.setNotifyOnCompletion(true, for: review)
                precondition(!overlay.isNudging, "Opting in must not replay a completion")
                changed[i].activityID = "next-review"
                store.ingest(changed)
                precondition(overlay.isNudging, "The next review should nudge after opting in")
                store.setNotifyOnCompletion(false, for: review)
                precondition(!overlay.isNudging, "Muting a visible completion should remove it")
                changed[i] = sample(review.id, .antigravity, review.title, .needsInput, Date())
                changed[i].isAgentLaunched = true
                store.ingest(changed)
                precondition(overlay.isNudging, "A quiet chat should still nudge for approval")
                overlay.clearAttentionNudge()
            }
            print("Native overlay checks passed. Registered \(Shortcut.allCases.count - missing.count)/\(Shortcut.allCases.count) global shortcuts.")
            if !missing.isEmpty { print("Unavailable: " + missing.map(\.glyph).joined(separator: ", ")) }
            NSApp.terminate(nil)
        }
    }

    static func diagnoseLiveSources() {
        // The Usage tab in words as it would open now: numbers, plans and times, no chat text.
        let started = Date()
        let usage = UsageCenter.shared.reports(now: started)
        let usageTime = Date().timeIntervalSince(started)
        for line in UsageStore.lines(usage, now: started) {
            print(line.hasPrefix(" ") ? line : "Usage, \(line):")
        }
        print(String(format: "Usage read in %.0f ms", usageTime * 1000))
        // Fetches only those switched on in Settings, as the app would; tokens are never printed.
        let fetching = UsageFetch.sources.filter { UsageCenter.shared.isOn($0) }
        print("Usage fetches switched on: " + (fetching.isEmpty ? "none" : fetching.map(\.name).joined(separator: ", ")))
        if !fetching.isEmpty {
            Task { @MainActor in
                let fetchStart = Date()
                let fetched = await UsageCenter.shared.refreshAll().filter { fetching.contains($0.source) }
                for line in UsageStore.lines(fetched) {
                    print(line.hasPrefix(" ") ? line : "Fetched usage, \(line):")
                }
                print(String(format: "Fetched in %.1f s", Date().timeIntervalSince(fetchStart)))
            }
        }
        let codex = CodexProvider()
        let claude = ClaudeProvider()
        let desktop = DesktopProvider()
        let summaries = SessionSummaryProvider()
        // The report counts summaries for every chat, as with the sidebar open.
        summaries.setWatching(true)
        let includesAutomation = UserDefaults.standard.bool(forKey: SessionStore.automationRunsPreferenceKey)
        let includesSubchats = UserDefaults.standard.bool(forKey: SessionStore.subchatsPreferenceKey)
        let queue = DispatchQueue(label: "SideEye.diagnostics", qos: .utility)
        queue.async {
            _ = claude.scan()
            queue.asyncAfter(deadline: .now() + 1.5) {
                let chats = claude.scan()
                let kept = chats.filter { includesSubchats || $0.isSubchat != true }
                if kept.count < chats.count { print("Claude Code: \(chats.count - kept.count) subchats left out") }
                let snapshot = codex.scan(includeAutomationRuns: includesAutomation) + kept + desktop.scan()
                _ = summaries.annotate(snapshot)
                queue.asyncAfter(deadline: .now() + 13) {
                    let sessions = summaries.annotate(snapshot)
                    DispatchQueue.main.async {
                        for source in Source.allCases {
                            let group = sessions.filter { $0.source == source }
                            let statuses = Dictionary(grouping: group, by: \.status).mapValues(\.count)
                            let report = statuses.sorted { $0.key.rawValue < $1.key.rawValue }
                                .map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: ", ")
                            let routes = group.filter { session in
                                switch session.route {
                                case .url(let url):
                                    guard let address = URL(string: url) else { return true }
                                    return NSWorkspace.shared.urlForApplication(toOpen: address) != nil
                                case .antigravity:
                                    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: AntigravityStore.bundleID) != nil
                                case .claude, .claudeBackground:
                                    return true
                                }
                            }
                            let count = group.filter { $0.stateSummary != nil }.count
                            let generated = summaries.generatedCount(in: group)
                            print("\(source.name): \(group.count) sessions, \(routes.count) routes available, \(count) summaries (\(generated) generated locally)" +
                                (report.isEmpty ? "" : " (\(report))"))
                        }
                        Task {
                            await summaries.shutdown()
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
    }

    /// `--brief-check`: has the real Codex CLI brief the newest chats from each app on this Mac and prints
    /// what it wrote and how long it took. Chat text goes to OpenAI, as when briefs are on. Nothing is saved.
    /// With a count of 0 it asks Codex nothing and draws copies of the briefs Side Eye has saved.
    @MainActor static func checkLiveBriefs() {
        let defaults = UserDefaults(suiteName: "side-eye.brief-live-check.\(UUID().uuidString)")
        defaults?.set(true, forKey: CodexBriefs.preferenceKey)
        let count = Int(ProcessInfo.processInfo.environment["SIDE_EYE_BRIEF_COUNT"] ?? "") ?? 3
        /// A copy, so the file of the Side Eye that is running stays as it is.
        func copied(_ file: URL?) -> URL? {
            guard count == 0, let file else { return nil }
            let copy = FileManager.default.temporaryDirectory.appending(path: "side-eye-check-\(UUID().uuidString).json")
            return (try? FileManager.default.copyItem(at: file, to: copy)) == nil ? nil : copy
        }
        let files = [copied(CodexBriefs.defaultFile), copied(ProjectSorter.defaultFile)]
        let briefs = count == 0 ? CodexBriefs(file: files[0], defaults: defaults, ask: { _ in
            try? await Task.sleep(for: .seconds(60))
            return .failed("not asked")
        }) : CodexBriefs(file: nil, defaults: defaults)
        Task {
            let sessions = await Task.detached {
                CodexProvider().scan(includeAutomationRuns: false) + ClaudeProvider().scan().filter { $0.isSubchat != true }
                    + DesktopProvider().scan()
            }.value
            // The newest chat of each app first, so each reader is tried.
            let newest = sessions.filter { $0.status != .unknown && $0.detail != Session.linkDetail }
                .sorted { $0.updatedAt > $1.updatedAt }
            var picked: [Session] = []
            for source in Source.allCases { if let first = newest.first(where: { $0.source == source }) { picked.append(first) } }
            picked.sort { $0.updatedAt > $1.updatedAt }
            // Asked for more than there are apps: the next newest chats, whatever their app.
            let first = Set(picked.map(\.id))
            picked = Array((picked + newest.filter { !first.contains($0.id) }).prefix(count == 0 ? 60 : count))
            let started = Date()
            if count > 0 { briefs.refresh(picked, all: true) }
            while count > 0, !briefs.updating.isEmpty || picked.contains(where: { briefs.brief(for: $0.id) == nil && briefs.problem == nil }) {
                try? await Task.sleep(for: .milliseconds(250))
                if Date().timeIntervalSince(started) > 400 { break }
            }
            for session in picked where count > 0 {
                print("\n== \(session.source.name) · \(session.title) · \(session.status.rawValue)")
                if let brief = briefs.brief(for: session.id) {
                    print("headline: \(brief.headline)\nstory: \(brief.story)\nnow: \(brief.now)\nso what: \(brief.soWhat)")
                    if let notes = brief.notes {
                        print("verdict: \(notes.verdict)\nline: \(notes.line) [\(notes.key)]\nreach: \(notes.reach.label)")
                        for point in notes.done { print("done: \(point.head): \(point.detail)") }
                        for point in notes.watch { print("\(point.stuck ? "needs you" : "look out"): \(point.head): \(point.detail)") }
                        if !notes.answers.isEmpty { print("answers: \(notes.answers.joined(separator: " / "))") }
                        for row in notes.picture.rows {
                            print("picture \(notes.picture.kind.rawValue): \(notes.picture.title): \(row)")
                        }
                    }
                } else {
                    print("no brief: \(briefs.problem ?? "unknown")")
                }
            }
            print("\nBriefed \(picked.count) chats in \(Int(Date().timeIntervalSince(started))) s.")
            // The same chats as Zoom draws them, when there is somewhere to put the pictures.
            if let path = ProcessInfo.processInfo.environment["SIDE_EYE_PREVIEW_DIRECTORY"] {
                let folder = URL(fileURLWithPath: path)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let store = SessionStore(defaults: nil)
                store.ingest(picked)
                let board = BoardController(store: store, defaults: nil, projects: ProjectSorter(file: files[1], isAvailable: { false }, ask: { _, _ in nil }),
                                            briefs: briefs, remembersFrame: false)
                board.show(activate: false)
                for (name, depth) in [("verdicts", ZoomDepth.verdict), ("lines", .line), ("full", .all)] {
                    board.board.depth = depth
                    try? await Task.sleep(for: .milliseconds(450))
                    board.render(to: folder.appendingPathComponent("live-\(name).png"))
                }
                board.close()
            }
            for file in files { if let file { try? FileManager.default.removeItem(at: file) } }
            NSApp.terminate(nil)
        }
    }

    private static func sample(_ id: String, _ source: Source, _ title: String,
                               _ status: SessionStatus, _ now: Date, activityID: String? = nil,
                               completedAt: Date? = nil, stateSummary: String? = nil) -> Session {
        Session(id: id, source: source, title: title, status: status, updatedAt: now,
                route: .url("https://example.com"), activityID: activityID, completedAt: completedAt,
                stateSummary: stateSummary)
    }
}
