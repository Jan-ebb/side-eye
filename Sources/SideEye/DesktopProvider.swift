import AppKit
import Foundation
import SQLite3

final class DesktopProvider: @unchecked Sendable {
    private static let recentInterval: TimeInterval = 48 * 60 * 60
    private let home: URL
    private let defaults: UserDefaults
    private var grokRosterURL: URL?
    private var grokRosterStamp: FileStamp?
    private var grokRows: [GrokRow] = []
    /// Every agent in Grok Bot's roster, however long ago it was active. Chats older than the scan
    /// window are not sessions, but Settings still needs to offer their agents as main agents.
    private(set) var grokAgents: [GrokAgent] = []
    private var grokTails: [String: (stamp: FileStamp, tail: GrokTail)] = [:]
    private var cursorRosterStamp: [String] = []
    private var cursorRosterRows: [CursorRosterRow] = []
    private var cursorCloudPhases: [String: String] = [:]
    private var antigravityStamp: [FileStamp?] = []
    private var antigravityChats: [AntigravityStore.Chat] = []
    private static let agentTurnsKey = "antigravityAgentTurns"
    let antigravityLaunches: AntigravityLaunchMonitor
    private let cursorIsOpen: @Sendable () -> Bool

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, defaults: UserDefaults = .standard,
         antigravityOwners: @escaping @Sendable (URL) -> AntigravityLaunches.Owners = { AntigravityLaunches.owners(home: $0) },
         cursorIsOpen: @escaping @Sendable () -> Bool = DesktopProvider.cursorAppIsOpen) {
        self.home = home
        self.defaults = defaults
        antigravityLaunches = AntigravityLaunchMonitor(home: home, owners: antigravityOwners)
        self.cursorIsOpen = cursorIsOpen
    }

    static let cursorAppIsOpen: @Sendable () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.todesktop.230313mzl4w4u92").isEmpty
    }

    func scan() -> [Session] {
        let cutoff = Date().addingTimeInterval(-Self.recentInterval)
        let cursor = Source.cursor.isEnabled(in: defaults) ? cursorSessions(since: cutoff) : []
        let grok = Source.grok.isEnabled(in: defaults) ? grokSessions(since: cutoff) : []
        if !Source.grok.isEnabled(in: defaults) { grokAgents = [] }
        let antigravity = Source.antigravity.isEnabled(in: defaults) ? antigravitySessions(since: cutoff) : []
        return cursor + grok + antigravity
    }

    /// Search reads the apps' own lists without a cutoff. A nil cutoff means metadata only:
    /// include archived chats and leave status to the live scan, without reading transcripts.
    func history() -> [Session] {
        var sessions: [Session] = []
        if Source.cursor.isEnabled(in: defaults) { sessions += cursorSessions(since: nil) }
        if Source.grok.isEnabled(in: defaults) { sessions += grokSessions(since: nil) }
        if Source.antigravity.isEnabled(in: defaults),
           let chats = AntigravityStore.chats(home: home, forHistory: true) {
            let turns = recordedAgentTurns
            sessions += chats.map { Self.antigravitySession($0, status: .idle, agentTurns: turns) }
        }
        return sessions
    }

    private var recordedAgentTurns: [String: Double] {
        defaults.dictionary(forKey: Self.agentTurnsKey) as? [String: Double] ?? [:]
    }

    private func antigravitySessions(since cutoff: Date) -> [Session] {
        // Antigravity writes its list, or the log beside it, whenever a chat changes.
        let list = home.appending(path: AntigravityStore.folder + "/conversation_summaries.db")
        let stamp = [FileStamp(url: list), FileStamp(url: URL(fileURLWithPath: list.path + "-wal"))]
        if stamp != antigravityStamp {
            if stamp[0] == nil {
                antigravityChats = []
                antigravityStamp = stamp
            } else if let chats = AntigravityStore.chats(home: home) {
                // A list that cannot be read this time keeps the last one on show and is tried again.
                antigravityChats = chats
                antigravityStamp = stamp
            }
        }
        let recent = antigravityChats.filter {
            $0.summary.isListed && Date(timeIntervalSince1970: $0.summary.modifiedAt) >= cutoff
        }
        // A process can appear or exit while the database stays unchanged. Keep only the
        // recent list's confirmed prompt times, separate from the user's per-chat choices.
        let previous = recordedAgentTurns
        let launches = recent.contains { $0.summary.isNoninteractiveCLI } ? antigravityLaunches.snapshot() : nil
        let turns = AntigravityLaunches.agentTurns(in: recent, owners: launches?.live ?? [:],
                                                   recent: launches?.recent ?? [:], previous: previous)
        if turns != previous { defaults.set(turns, forKey: Self.agentTurnsKey) }
        guard !recent.isEmpty else { return [] }
        let open = AntigravityStore.isOpen(home: home)
        return recent.map { chat in
            // A CLI can keep working with the desktop daemon closed, whoever started it.
            let liveCLI = chat.summary.isNoninteractiveCLI && launches?.live[chat.id.lowercased()] != nil
            return Self.antigravitySession(chat, status: chat.summary.status(open: open || liveCLI), agentTurns: turns)
        }
    }

    private static func antigravitySession(_ chat: AntigravityStore.Chat, status: SessionStatus,
                                           agentTurns: [String: Double]) -> Session {
        let summary = chat.summary
        let updatedAt = Date(timeIntervalSince1970: summary.modifiedAt)
        return Session(
            id: "antigravity:\(chat.id)", source: .antigravity,
            title: displayTitle(summary.title, fallback: "Antigravity chat"),
            detail: summary.folder ?? "",
            status: status, updatedAt: updatedAt,
            route: .antigravity(chat: chat.id),
            // Antigravity knows whether you had the chat open since, so a read reply stays in Review without a dot.
            reviewedBySource: status == .ready && !summary.isUnread ? true : nil,
            completedAt: status == .ready ? updatedAt : nil,
            isAgentLaunched: summary.isNoninteractiveCLI && agentTurns[chat.id.lowercased()] == summary.askedAt
        )
    }

    private func cursorSessions(since cutoff: Date?) -> [Session] {
        let url = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        var sessions: [Session] = []
        if let database = ReadOnlyDatabase(url) {
            sessions = cursorLocalSessions(in: database, since: cutoff) + cursorCloudSessions(in: database, since: cutoff)
        }
        // Cursor 3's agents window keeps its own list and no longer updates the editor's. A chat both
        // lists know is taken from the one that heard from it last.
        var places = Dictionary(sessions.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var hidden: Set<String> = []
        let rows = cursorRoster(forHistory: cutoff == nil)
        let open = cutoff != nil && !rows.isEmpty && cursorIsOpen()
        for row in rows {
            guard Self.validAgentID(row.sessionId), let stamp = row.updatedAtMs else { continue }
            let id = "cursor:\(row.sessionId)"
            let session = Self.cursorRosterSession(
                row, cloudPhase: row.hostId == "cloud" ? cursorCloudPhases[row.sessionId] : nil, since: cutoff, cursorIsOpen: open)
            if let place = places[id] {
                guard Date(timeIntervalSince1970: stamp / 1000) >= sessions[place].updatedAt else { continue }
                // A newer roster can hide an editor row, e.g. a worker, or an archive in the live scan.
                if let session { sessions[place] = session } else { hidden.insert(id) }
            } else if let session {
                places[id] = sessions.count
                sessions.append(session)
            }
        }
        return hidden.isEmpty ? sessions : sessions.filter { !hidden.contains($0.id) }
    }

    /// Where Cursor's agents window keeps what its page stored: a Chromium localStorage folder.
    static let cursorRosterFolder = "Library/Application Support/Cursor/Partitions/molten/Local Storage/leveldb"
    static let cursorRosterKey = "molten-glass.boot-roster"
    static let cursorCloudKey = "molten-glass.boot-cloud"
    static let cursorRosterOrigin = "cursor-file://renderer"

    /// The roster Cursor's agents window saves after any of its chats changes: local and cloud agents,
    /// each with whether it is running, waiting for you or unread. Beside it Cursor saves a list of
    /// cloud agents with the phase each is in, which is read along with it. Chromium writes both to
    /// disk about once a minute at most, so what is read here can be that far behind.
    private func cursorRoster(forHistory: Bool) -> [CursorRosterRow] {
        let folder = home.appending(path: Self.cursorRosterFolder)
        if forHistory {
            return LevelDBReader.localStorageText(key: Self.cursorRosterKey, origin: Self.cursorRosterOrigin, in: folder)
                .flatMap(Self.cursorRosterRows(in:)) ?? []
        }
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? [])
            .filter { ["log", "ldb"].contains($0.pathExtension) }
        let stamp = files.compactMap { url -> String? in
            guard let stamp = FileStamp(url: url) else { return nil }
            return "\(url.lastPathComponent) \(stamp.size) \(stamp.modified.timeIntervalSince1970)"
        }.sorted()
        if stamp != cursorRosterStamp {
            cursorRosterStamp = stamp
            let texts = stamp.isEmpty ? [:] : LevelDBReader.localStorageTexts(
                keys: [Self.cursorRosterKey, Self.cursorCloudKey], origin: Self.cursorRosterOrigin, in: folder)
            if let text = texts[Self.cursorRosterKey], !text.isEmpty {
                // A roster caught halfway through being written keeps the last good one on show.
                if let rows = Self.cursorRosterRows(in: text) { cursorRosterRows = rows }
            } else {
                cursorRosterRows = []
            }
            if let text = texts[Self.cursorCloudKey], !text.isEmpty {
                if let phases = Self.cursorCloudPhases(in: text) { cursorCloudPhases = phases }
            } else {
                cursorCloudPhases = [:]
            }
        }
        return cursorRosterRows
    }

    /// The saved value is the signed-in account, a line break, then the roster as JSON.
    static func cursorRosterRows(in text: String) -> [CursorRosterRow]? {
        guard let lineBreak = text.firstIndex(of: "\n"),
              let roster = try? JSONDecoder().decode(CursorRoster.self, from: Data(text[text.index(after: lineBreak)...].utf8))
        else { return nil }
        return roster.snapshot.agents.compactMap(\.row)
    }

    /// The phase of each cloud agent in the list Cursor saves beside the roster: "starting", "running",
    /// "ready", "error", "expired" or "archived". The value has the same account line as the roster.
    static func cursorCloudPhases(in text: String) -> [String: String]? {
        guard let lineBreak = text.firstIndex(of: "\n"),
              let list = try? JSONDecoder().decode(CursorCloudList.self, from: Data(text[text.index(after: lineBreak)...].utf8))
        else { return nil }
        var phases: [String: String] = [:]
        for agent in list.agents {
            if let id = agent.sessionId, let phase = agent.phase { phases[id] = phase }
        }
        return phases
    }

    static func cursorRosterSession(_ row: CursorRosterRow, cloudPhase: String? = nil, since cutoff: Date?,
                                    cursorIsOpen: Bool) -> Session? {
        // Chats from other apps that Cursor lists, such as Claude Code, are read from those apps.
        guard validAgentID(row.sessionId), cutoff == nil || row.archived != true, row.draft != true, row.parentId == nil,
              row.cloudSubagent != true, row.source != "third_party", let stamp = row.updatedAtMs,
              let activity = Int64(exactly: stamp.rounded(.towardZero)) else { return nil }
        let updatedAt = Date(timeIntervalSince1970: stamp / 1000)
        if let cutoff, updatedAt < cutoff { return nil }
        let isCloud = row.hostId == "cloud"
        let status = cutoff == nil ? .idle : cursorStatus(row, cloudPhase: cloudPhase, cursorIsOpen: cursorIsOpen)
        return Session(
            id: "cursor:\(row.sessionId)", source: .cursor,
            title: displayTitle(row.title, fallback: isCloud ? "Cursor cloud agent" : "Cursor chat"),
            detail: cursorDetail(isCloud: isCloud, place: row.place), status: status, updatedAt: updatedAt,
            route: isCloud
                ? agentRoute(scheme: "cursor", authority: "anysphere.cursor-deeplink", path: "/background-agent", id: row.sessionId, queryName: "bcId")
                : agentRoute(scheme: "cursor", authority: "anysphere.cursor-deeplink", path: "/agent", id: row.sessionId),
            activityID: cutoff == nil ? nil : String(activity),
            reviewedBySource: status == .ready && row.unread != true ? true : nil,
            completedAt: status == .ready ? updatedAt : nil,
            repository: row.place?.repository
        )
    }

    private static func cursorStatus(_ row: CursorRosterRow, cloudPhase: String?, cursorIsOpen: Bool) -> SessionStatus {
        var running: Bool
        switch cloudPhase {
        // Cursor saves a cloud agent's phase the moment it changes and the roster some seconds later,
        // so the roster can still call a run idle that has begun, or running that has ended.
        case "starting", "running": running = true
        case "ready": running = false
        default: running = row.status == "running" || (row.runningTurnId != nil && row.runningTurnId != "cloud-parked")
        }
        // The phase is the agent's own turn only: one that finished its turn while subagents or project
        // workers carry on is still at work, as Cursor's own list shows it.
        running = running || row.isDelegating
        if row.status == "awaiting-input" || row.hasHelperWaiting {
            return .needsInput
        } else if running {
            // Cursor saves the roster only while it is open, so a closed Cursor's "running" may be long over.
            return cursorIsOpen ? .working : .unknown
        } else if row.unread == true || row.noTurnRan != true {
            // A finished reply you have read stays in Review, marked read, instead of turning idle.
            return .ready
        }
        return .idle
    }

    /// A local agent's folder, as Codex shows one; a cloud agent's repository after "Cloud agent".
    static func cursorDetail(isCloud: Bool, place: CursorPlace?) -> String {
        if isCloud {
            let name = place?.repository?.split(separator: "/").last.map(String.init) ?? place?.folder
            return name.map { "Cloud agent  ·  " + $0 } ?? "Cloud agent"
        }
        return place?.folder ?? ""
    }

    private func cursorLocalSessions(in database: ReadOnlyDatabase, since cutoff: Date?) -> [Session] {
        // Search only needs headers. The live scan limits these before looking up generation status.
        let query = cutoff == nil ? """
        SELECT composerId, recency, value, NULL, NULL FROM composerHeaders
        WHERE COALESCE(isSubagent, 0) = 0
        """ : """
        WITH recent AS (
            SELECT composerId, recency, value FROM composerHeaders
            WHERE COALESCE(isArchived, 0) = 0 AND COALESCE(isSubagent, 0) = 0 AND recency >= ?1
            ORDER BY recency DESC LIMIT 60
        ), bodies AS (
            SELECT recent.composerId, recent.recency, recent.value,
                   CASE WHEN length(body.value) < 8000000 AND json_valid(body.value) THEN body.value END AS json
            FROM recent LEFT JOIN cursorDiskKV AS body ON body.key = 'composerData:' || recent.composerId
        )
        SELECT composerId, recency, value,
               json_extract(json, '$.status'),
               json_extract(json, '$.lastUpdatedAt')
        FROM bodies
        """
        return database.read(query, bind: { statement in
            if let cutoff { sqlite3_bind_int64(statement, 1, Int64(cutoff.timeIntervalSince1970 * 1000)) }
        }) { row -> Session? in
            guard let id = row.string(0), Self.validAgentID(id),
                  let value = row.data(2),
                  let header = try? JSONDecoder().decode(CursorHeader.self, from: value),
                  header.isDraft != true else { return nil }
            let generation = row.string(3)
            let status: SessionStatus
            if cutoff == nil {
                status = .idle
            } else if header.hasBlockingPendingActions == true || header.hasPendingPlan == true {
                status = .needsInput
            } else if generation == "generating" {
                status = .working
            } else if header.hasUnreadMessages == true || generation == "completed" {
                // A finished reply you have read stays in Review, marked read, instead of turning idle.
                status = .ready
            } else {
                status = .idle
            }
            let lastWrite = row.int64(4)
            let completion = generation == "completed" || status == .ready
                ? Self.milliseconds(lastWrite > 0 ? lastWrite : row.int64(1)) : nil
            return Session(
                id: "cursor:\(id)", source: .cursor, title: Self.displayTitle(header.name, fallback: "Cursor chat"),
                status: status, updatedAt: Self.milliseconds(row.int64(1)),
                route: Self.agentRoute(scheme: "cursor", authority: "anysphere.cursor-deeplink", path: "/agent", id: id),
                activityID: cutoff == nil ? nil : String(row.int64(1)),
                reviewedBySource: status == .ready && header.hasUnreadMessages != true ? true : nil,
                completedAt: completion
            )
        }
    }

    private func cursorCloudSessions(in database: ReadOnlyDatabase, since cutoff: Date?) -> [Session] {
        let account = database.read("SELECT value FROM ItemTable WHERE key = 'glass.lastSignedInAuthId'") {
            $0.string(0)
        }.first
        guard let account, !account.isEmpty,
              let suffix = account.addingPercentEncoding(withAllowedCharacters: Self.componentCharacters)
        else { return [] }
        let key = "cloudAgentRepository.agents." + suffix
        let query = "SELECT value FROM ItemTable WHERE key = ?1 AND length(value) <= 4000000"
        let rows = database.read(query, bind: {
            sqlite3_bind_text($0, 1, key, -1, ReadOnlyDatabase.transient)
        }) { row -> [CursorCloudRow]? in
            guard let data = row.data(0) else { return nil }
            return try? JSONDecoder().decode([CursorCloudRow].self, from: data)
        }.first ?? []
        return rows.compactMap { row in
            guard Self.validAgentID(row.bcId), row.isKilled != true,
                  (cutoff == nil && row.isArchived == true) ||
                  (row.isArchived != true && row.workflowStatus != 4 && row.workflowStatus != 5) else { return nil }
            let stamp = max(row.lastMessageActivityAtMs ?? 0, row.updatedAt ?? 0, row.createdAt ?? 0)
            let updatedAt = Self.milliseconds(stamp)
            if let cutoff, updatedAt < cutoff { return nil }
            let status: SessionStatus
            if cutoff == nil {
                status = .idle
            } else if row.hasPendingInteraction == true {
                status = .needsInput
            } else if [1, 6, 7].contains(row.workflowStatus ?? 0) ||
                        ((row.workflowStatus ?? 0) == 0 && [1, 4].contains(row.status ?? 0)) {
                status = .working
            } else if row.isUnread == true || [2, 3].contains(row.workflowStatus ?? 0)
                        || ((row.workflowStatus ?? 0) == 0 && [2, 3].contains(row.status ?? 0)) {
                // Finished or failed runs stay in Review once read, marked read, instead of turning idle.
                status = .ready
            } else {
                status = .idle
            }
            return Session(
                id: "cursor:\(row.bcId)", source: .cursor, title: Self.displayTitle(row.name, fallback: "Cursor cloud agent"),
                detail: "Cloud agent", status: status, updatedAt: updatedAt,
                route: Self.agentRoute(scheme: "cursor", authority: "anysphere.cursor-deeplink", path: "/background-agent", id: row.bcId, queryName: "bcId"),
                activityID: cutoff == nil ? nil : String(row.lastMessageActivityAtMs ?? stamp),
                reviewedBySource: status == .ready && row.isUnread != true ? true : nil,
                completedAt: status == .ready ? Self.milliseconds(row.lastMessageActivityAtMs ?? stamp) : nil
            )
        }
    }

    private func grokSessions(since cutoff: Date?) -> [Session] {
        let root = home.appending(path: "Library/Application Support/Grok Bot/sand-client-persistence")
        // Read the roster identified by Grok Bot's account pointer.
        let slotURL = root.appending(path: Self.grokBlobName("sand.client.slice.client-meta.account-slot"))
        guard let slot: GrokEnvelope<String> = Self.decodeBlob(at: slotURL, maximumSize: 4096),
              !slot.value.isEmpty,
              let account = slot.value.addingPercentEncoding(withAllowedCharacters: Self.componentCharacters)
        else {
            grokRosterURL = nil
            grokRosterStamp = nil
            grokRows = []
            grokAgents = []
            return []
        }
        let url = root.appending(path: Self.grokBlobName("sand.client.slice.account.\(account).roster.last-roster"))
        guard let stamp = FileStamp(url: url) else {
            grokRosterURL = nil
            grokRosterStamp = nil
            grokRows = []
            grokAgents = []
            return []
        }
        if stamp != grokRosterStamp || url != grokRosterURL {
            if let roster: GrokEnvelope<GrokRoster> = Self.decodeBlob(at: url, maximumSize: 2_000_000) {
                grokRows = roster.value.rows
                grokAgents = grokRows.compactMap { row in
                    guard Self.validAgentID(row.id), row.isHiddenFromSidebar != true,
                          row.isRemovedFromSidebar != true else { return nil }
                    return GrokAgent(id: "grok:\(row.id)", title: Self.displayTitle(
                        row.name, fallback: Self.displayTitle(row.title, fallback: "Grok Bot chat")),
                                     createdAt: row.createdAt.map(Self.milliseconds))
                }
                grokRosterURL = url
                grokRosterStamp = stamp
            } else if url != grokRosterURL {
                grokRosterURL = nil
                grokRosterStamp = nil
                grokRows = []
                grokAgents = []
            }
        }
        guard grokRosterURL == url else { return [] }
        let now = Date()
        let prefix = "sand.client.slice.account.\(account)."
        return grokRows.compactMap { row in
            guard Self.validAgentID(row.id), row.isHiddenFromSidebar != true, row.isRemovedFromSidebar != true else { return nil }
            let activity = max(row.localActivityAt ?? 0, row.lastActivityAt ?? 0)
            let updatedAt = Self.milliseconds(activity > 0 ? activity : (row.createdAt ?? 0))
            if let cutoff, updatedAt < cutoff { return nil }
            // Grok Bot keeps no running flag on disk, so read the end of a recently active transcript.
            let tail = cutoff != nil && now.timeIntervalSince(updatedAt) < Self.grokTailWindow
                ? grokTail(at: root.appending(path: Self.grokBlobName(prefix + "transcript.replicas." + row.id)), id: row.id)
                : nil
            let unread = row.hasUnread == true || (row.unreadCount ?? 0) > 0 || (row.unreadThreadCount ?? 0) > 0
            let status = cutoff == nil ? .idle : Self.grokStatus(
                awaitingInput: row.awaitingUserResponse != nil, unread: unread,
                agentRepliedLast: tail.map { !$0.fromUser } ?? Self.grokAgentSpokeLast(row.newestEntryId ?? row.lastMessageId),
                tail: tail, now: now)
            return Session(
                id: "grok:\(row.id)", source: .grok,
                title: Self.displayTitle(row.name, fallback: Self.displayTitle(row.title, fallback: "Grok Bot chat")),
                status: status, updatedAt: updatedAt,
                route: Self.agentRoute(scheme: "grokbot", authority: "app", path: "/v1/agent", id: row.id),
                activityID: cutoff == nil ? nil : row.awaitingUserResponse?.since.map(String.init) ?? row.newestEntryId ?? row.lastMessageId,
                // Grok Bot knows whether you read the reply, so a read one stays in Review without a dot.
                reviewedBySource: status == .ready && !unread ? true : nil,
                completedAt: status == .ready ? updatedAt : nil
            )
        }
    }

    /// How long a sent message counts as the agent working on it, and how long a progress note does.
    // Grok Bot records no running flag, so Working is read from the end of the transcript. The windows
    // come from timing the turns in one long Grok Bot history, with room to spare: a request from you got
    // its first answer within 3 minutes every time, and one from another agent within 15; after a message that looks like progress, more followed in 85%
    // of cases and almost never after 5 silent minutes; after any other message, more followed in 48%
    // of cases, mostly within seconds, and in 16% once 20 seconds had passed.
    static let grokTailWindow: TimeInterval = 30 * 60
    static let grokRequestWindow: TimeInterval = 10 * 60
    static let grokAgentRequestWindow: TimeInterval = 15 * 60
    static let grokProgressWindow: TimeInterval = 5 * 60
    static let grokSettleWindow: TimeInterval = 20

    /// Grok Bot names your messages "t<turn>u"; the agent's carry a sequence number or an outbound ID.
    static func grokAgentSpokeLast(_ entryID: String?) -> Bool {
        guard let entryID, !entryID.isEmpty else { return false }
        return entryID.range(of: #"\At[0-9]+u\z"#, options: .regularExpression) == nil
    }

    static func grokStatus(awaitingInput: Bool, unread: Bool, agentRepliedLast: Bool, tail: GrokTail?,
                           now: Date) -> SessionStatus {
        if awaitingInput { return .needsInput }
        if let tail {
            let age = now.timeIntervalSince(tail.date)
            if tail.isStreaming && age < grokAgentRequestWindow { return .working }
            let window: TimeInterval
            if tail.fromUser {
                // A request waits for its first answer.
                window = tail.fromAgent ? grokAgentRequestWindow : grokRequestWindow
            } else if tail.answeredWidget {
                // You answered the agent's question, so it owes you the next message.
                window = grokRequestWindow
            } else {
                // Agents usually send several messages in a row, so the newest one is not yet the last.
                window = looksLikeProgress(tail) ? grokProgressWindow : grokSettleWindow
            }
            if age < window { return .working }
        }
        // A reply you have read is still finished work: it stays in Review until you archive it.
        return unread || agentRepliedLast ? .ready : .idle
    }

    /// True for a message that is probably not the agent's last: a short first reply to a request,
    /// in any language, or wording that promises more.
    static func looksLikeProgress(_ tail: GrokTail) -> Bool {
        guard !tail.fromUser, let text = tail.text else { return false }
        return (tail.opensReply && text.count <= 300) || soundsInProgress(text)
    }

    /// True for an interim note that promises more, not for a final answer. The promise can open any
    /// sentence and often follows a short lead-in: "Great, I'll create…", "Hi Sam! I'm starting…".
    static func soundsInProgress(_ text: String) -> Bool {
        let text = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 600 else { return false }
        let openings = ["i'm ", "i am ", "i'll ", "i will ", "let me ", "working on", "looking into", "checking ",
                        "searching ", "digging ", "pulling ", "moving ", "on it", "one moment", "give me a",
                        "hang tight", "starting ", "kicking off", "running "]
        for sentence in sentences(in: text) {
            if openings.contains(where: sentence.hasPrefix) { return true }
            if let comma = sentence.range(of: ", "),
               sentence.distance(from: sentence.startIndex, to: comma.lowerBound) <= 14,
               openings.contains(where: sentence[comma.upperBound...].hasPrefix) { return true }
        }
        let markers = ["is running", "still running", "will take a few", "take a few minutes", "in the background",
                       "i'll send", "i'll follow up", "i'll let you know", "get back to you", "be right back",
                       "still working"]
        return markers.contains(where: text.contains)
    }

    /// Splits at sentence punctuation followed by a space, and at line breaks.
    private static func sentences(in text: String) -> [Substring] {
        var sentences: [Substring] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let character = text[index]
            if character.isNewline || (".!?:;".contains(character) && (next == text.endIndex || text[next].isWhitespace)) {
                let sentence = text[start..<next].drop(while: \.isWhitespace)
                if !sentence.isEmpty { sentences.append(sentence) }
                start = next
            }
            index = next
        }
        let rest = text[start...].drop(while: \.isWhitespace)
        if !rest.isEmpty { sentences.append(rest) }
        return sentences
    }

    static let grokTranscriptLimit = 8_000_000

    private func grokTail(at url: URL, id: String) -> GrokTail? {
        guard let stamp = FileStamp(url: url) else { return nil }
        if let cached = grokTails[id], cached.stamp == stamp { return cached.tail }
        guard let transcript: GrokEnvelope<GrokTranscriptTail> = Self.decodeBlob(at: url, maximumSize: Self.grokTranscriptLimit)
        else { return nil }
        let messages = transcript.value.entries.filter { $0.kind == "message" || $0.kind == "send-message" }
        guard let last = messages.last, let timestamp = last.timestampMs else { return nil }
        let fromUser = last.isRequest
        // An agent message opens the reply when the message before it is the request it answers, or a
        // question the agent put to you: answering a widget adds no message of yours to the transcript.
        let previous = messages.dropLast().last
        let opensReply = !fromUser && (previous?.isRequest == true || previous?.isWidget == true)
        let tail = GrokTail(fromUser: fromUser, text: last.message?.content ?? last.content,
                            date: Self.milliseconds(timestamp), fromAgent: fromUser && last.fromAgent,
                            opensReply: opensReply, isStreaming: last.isStreaming,
                            answeredWidget: last.isWidget && last.wasAnswered)
        grokTails[id] = (stamp, tail)
        return tail
    }

    private static func milliseconds(_ value: Int64) -> Date {
        Date(timeIntervalSince1970: Double(value) / 1000)
    }

    private static func displayTitle(_ title: String?, fallback: String) -> String {
        let clean = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return clean.isEmpty ? fallback : String(clean.prefix(180))
    }

    static let componentCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")

    private static func validAgentID(_ id: String) -> Bool {
        id.count <= 128 && id.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil
    }

    private static func agentRoute(scheme: String, authority: String, path: String, id: String, queryName: String = "id") -> Route {
        // The ID is restricted to URL-safe characters by validAgentID.
        .url("\(scheme)://\(authority)\(path)?\(queryName)=\(id)")
    }

    static func grokBlobName(_ key: String) -> String {
        // Grok Bot names cache files using lowercase, unpadded RFC 4648 Base32.
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        var output: [UInt8] = []
        var accumulator = 0
        var bits = 0
        for byte in key.utf8 {
            accumulator = (accumulator << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(alphabet[(accumulator >> bits) & 31])
            }
            accumulator &= (1 << bits) - 1
        }
        if bits > 0 {
            output.append(alphabet[(accumulator << (5 - bits)) & 31])
        }
        return String(decoding: output, as: UTF8.self) + ".blob"
    }

    private static func decodeBlob<T: Decodable>(at url: URL, maximumSize: Int) -> T? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumSize,
              let data = try? Data(contentsOf: url), data.count <= maximumSize
        else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

private struct CursorHeader: Decodable {
    let name: String?
    let isDraft: Bool?
    let hasBlockingPendingActions: Bool?
    let hasPendingPlan: Bool?
    let hasUnreadMessages: Bool?
}

private struct CursorCloudRow: Decodable {
    let bcId: String
    let name: String?
    let status: Int?
    let workflowStatus: Int?
    let isUnread: Bool?
    let hasPendingInteraction: Bool?
    let isArchived: Bool?
    let isKilled: Bool?
    let lastMessageActivityAtMs: Int64?
    let updatedAt: Int64?
    let createdAt: Int64?
}

private struct CursorRoster: Decodable {
    let snapshot: Snapshot

    struct Snapshot: Decodable {
        let agents: [Entry]
    }

    /// A row Cursor wrote in a shape this app does not know is left out; the others still count.
    struct Entry: Decodable {
        let row: CursorRosterRow?

        init(from decoder: Decoder) throws {
            var row = try? CursorRosterRow(from: decoder)
            // Read on their own, so a folder written in an unknown shape costs the folder, not the chat.
            row?.place = CursorPlace(from: decoder)
            self.row = row
        }
    }
}

/// Where a Cursor agent works: its folder and the repository's remote.
struct CursorPlace: Decodable, Equatable {
    var workspace: String? = nil
    var repoRoot: String? = nil
    var remoteUrl: String? = nil

    init(workspace: String? = nil, repoRoot: String? = nil, remoteUrl: String? = nil) {
        self.workspace = workspace
        self.repoRoot = repoRoot
        self.remoteUrl = remoteUrl
    }

    init(from decoder: Decoder) {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        workspace = try? values?.decode(String.self, forKey: .workspace)
        repoRoot = try? values?.decode(String.self, forKey: .repoRoot)
        remoteUrl = try? values?.decode(String.self, forKey: .remoteUrl)
    }

    enum CodingKeys: String, CodingKey {
        case workspace, repoRoot, remoteUrl
    }

    /// The folder's name: the repository's own, not a worktree's.
    var folder: String? {
        guard let path = repoRoot ?? workspace, path.hasPrefix("/") else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    var repository: String? { remoteUrl.flatMap(GitRemote.repository(fromURL:)) }
}

/// The list of cloud agents Cursor's agents window saves beside its roster.
private struct CursorCloudList: Decodable {
    let agents: [Agent]

    /// An agent written in a shape this app does not know has no phase here; the others still count.
    struct Agent: Decodable {
        let sessionId: String?
        let phase: String?

        init(from decoder: Decoder) throws {
            let values = try? decoder.container(keyedBy: CodingKeys.self)
            sessionId = try? values?.decode(String.self, forKey: .sessionId)
            phase = try? values?.decode(String.self, forKey: .phase)
        }

        enum CodingKeys: String, CodingKey {
            case sessionId, phase
        }
    }
}

/// One agent in the roster of Cursor's agents window.
struct CursorRosterRow: Decodable, Equatable {
    let sessionId: String
    var hostId: String? = nil
    var title: String? = nil
    /// "running", "awaiting-input" or "idle".
    var status: String? = nil
    var updatedAtMs: Double? = nil
    var runningTurnId: String? = nil
    var archived: Bool? = nil
    var unread: Bool? = nil
    var draft: Bool? = nil
    var noTurnRan: Bool? = nil
    var cloudSubagent: Bool? = nil
    var parentId: String? = nil
    /// "third_party" marks a chat from another app that Cursor only lists.
    var source: String? = nil
    /// The chat has handed work on: to subagents, or as a project's lead to the project's workers, which
    /// the roster does not list. Cursor keeps such a chat working, or waiting for you when one of them
    /// is, whatever its own status says.
    var subagentsRunning: Bool? = nil
    var subagentsWaiting: Bool? = nil
    var projectWorkersRunning: Bool? = nil
    var waitingWorkerIds: [String]? = nil
    /// Read apart from the rest: see `CursorRoster.Entry`.
    var place: CursorPlace? = nil

    var isDelegating: Bool { subagentsRunning == true || projectWorkersRunning == true }
    var hasHelperWaiting: Bool { subagentsWaiting == true || waitingWorkerIds?.isEmpty == false }
}

/// The newest message in a Grok Bot transcript and how it sits in its turn.
struct GrokTail: Equatable {
    /// True when the newest message is a request, from you or from another agent.
    let fromUser: Bool
    let text: String?
    let date: Date
    /// For a request: another agent sent it, not you.
    var fromAgent = false
    /// For an agent message: it is the first one since the request it answers.
    var opensReply = false
    /// Grok Bot is still writing this message.
    var isStreaming = false
    /// The newest message is a question from the agent that you have already answered.
    var answeredWidget = false
}

private struct GrokTranscriptTail: Decodable {
    let entries: [Entry]

    struct Entry: Decodable {
        struct Outgoing: Decodable {
            let content: String?
            let type: String?
            init(from decoder: Decoder) throws {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                content = try? fields?.decodeIfPresent(String.self, forKey: .content)
                type = try? fields?.decodeIfPresent(String.self, forKey: .type)
            }
            private enum CodingKeys: String, CodingKey { case content, type }
        }

        let kind: String
        let role: String?
        let content: String?
        let message: Outgoing?
        let timestampMs: Int64?
        let isStreaming: Bool
        /// Requests from other agents carry a fromAgent object; yours do not.
        let fromAgent: Bool

        /// You answered this widget. The answer is stored on the widget, not as a message of yours.
        let wasAnswered: Bool

        /// A message the agent has to answer: yours, or one another agent sent it.
        var isRequest: Bool { kind == "message" && role == "user" }
        /// A question or approval the agent put to you.
        var isWidget: Bool { kind == "send-message" && (message?.type == "widget" || message?.type == "auto-review-approval") }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = (try? fields.decode(String.self, forKey: .kind)) ?? ""
            role = try? fields.decodeIfPresent(String.self, forKey: .role)
            content = try? fields.decodeIfPresent(String.self, forKey: .content)
            message = try? fields.decodeIfPresent(Outgoing.self, forKey: .message)
            timestampMs = try? fields.decodeIfPresent(Int64.self, forKey: .timestampMs)
            isStreaming = (try? fields.decodeIfPresent(Bool.self, forKey: .isStreaming)) == true
            fromAgent = fields.contains(.fromAgent) && (try? fields.decodeNil(forKey: .fromAgent)) != true
            wasAnswered = fields.contains(.respondedValue) && (try? fields.decodeNil(forKey: .respondedValue)) != true
        }

        private enum CodingKeys: String, CodingKey {
            case kind, role, content, message, timestampMs, isStreaming, fromAgent, respondedValue
        }
    }
}

private struct GrokEnvelope<Value: Decodable>: Decodable {
    let value: Value
}

private struct GrokRoster: Decodable {
    let rows: [GrokRow]
}

private struct GrokRow: Decodable {
    let id: String
    let name: String?
    let title: String?
    let isHiddenFromSidebar: Bool?
    let isRemovedFromSidebar: Bool?
    let hasUnread: Bool?
    let unreadCount: Int?
    let unreadThreadCount: Int?
    let awaitingUserResponse: AwaitingResponse?
    let createdAt: Int64?
    let lastActivityAt: Int64?
    let localActivityAt: Int64?
    let lastMessageId: String?
    let newestEntryId: String?

    struct AwaitingResponse: Decodable {
        let since: Int64?

        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            since = try? container?.decodeIfPresent(Int64.self, forKey: .since)
        }

        private enum CodingKeys: String, CodingKey { case since }
    }
}

private struct FileStamp: Equatable {
    let modified: Date
    let size: Int

    init?(url: URL) {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
        self.modified = modified
        self.size = size
    }
}

private final class ReadOnlyDatabase {
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let handle: OpaquePointer

    init?(_ url: URL) {
        guard let database = ReadOnlySQLite.open(url) else { return nil }
        handle = database
        sqlite3_busy_timeout(database, 60)
    }

    deinit {
        sqlite3_close(handle)
    }

    func read<Value>(
        _ query: String,
        bind: (OpaquePointer) -> Void = { _ in },
        map: (Row) -> Value?
    ) -> [Value] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            sqlite3_finalize(statement)
            return []
        }
        defer { sqlite3_finalize(statement) }
        bind(statement)
        var result: [Value] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let value = map(Row(statement: statement)) {
                result.append(value)
            }
        }
        return result
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func string(_ index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }

        func data(_ index: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        }

        func int64(_ index: Int32) -> Int64 {
            sqlite3_column_int64(statement, index)
        }
    }
}
