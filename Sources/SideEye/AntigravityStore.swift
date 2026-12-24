import Foundation
import SQLite3

/// Reads the records Antigravity keeps of its chats, in `~/.gemini/antigravity`.
///
/// `conversation_summaries.db` has one row per chat. The row's `raw_summary` is the record Antigravity
/// draws its own chat list from: the title, when the chat last changed, whether the agent is running,
/// every step that waits for you, and what you did with the chat, such as reading or archiving it.
/// The steps of a chat are in `conversations/<chat>.db`, one row per step. Both hold protocol buffers.
enum AntigravityStore {
    static let folder = ".gemini/antigravity"
    static let bundleID = "com.google.antigravity"

    static let maximumSummarySize = 1_000_000
    static let maximumChats = 300
    /// How far back to look for the newest message you sent, and how much of the answer to keep.
    static let maximumSteps = 60
    static let maximumStepSize = 2_000_000
    static let maximumText = 2_500

    // MARK: The list of chats

    struct Chat: Equatable {
        var id: String
        var summary: Summary
    }

    /// What Antigravity records about one chat. Times are seconds since 1970.
    struct Summary: Equatable {
        var title: String?
        var modifiedAt: Double = 0
        /// When you last sent a message, and when you last had the chat open.
        var askedAt: Double = 0
        var viewedAt: Double = 0
        /// 1 is idle, 2 running, 3 canceling and 4 busy.
        var runStatus: UInt64 = 0
        /// How the chat was launched. An interactive chat can also be busy in the background.
        var isNoninteractiveCLI = false
        var isBusyInBackground = false
        var hasRunningSubagents = false
        var isWaiting = false
        /// The question the agent put to you, if that is what it waits for.
        var question: String?
        var isKilled = false
        var stoppedOnError = false
        var isMarkedUnread = false
        /// False for a chat Antigravity keeps out of its own list: an archived one, a subagent's, a
        /// side question, one of the chats it starts by itself.
        var isListed = true
        /// The folder the chat works in, if it has one.
        var folder: String?

        /// The chat's state. `open` says whether Antigravity is running: a chat it left marked as
        /// running when it quit is not running.
        func status(open: Bool) -> SessionStatus {
            if isKilled { return .idle }
            if isWaiting { return .needsInput }
            let runs = (2...4).contains(runStatus) || hasRunningSubagents || isBusyInBackground
            if runs && open { return .working }
            return modifiedAt > askedAt ? .ready : .idle
        }

        /// Antigravity's own rule: changed since you last had it open, to the second.
        var isUnread: Bool { isMarkedUnread || modifiedAt.rounded(.down) > viewedAt }
    }

    /// The live scan reads the newest rows. Search reads the whole list, one summary at a time.
    static func chats(home: URL, forHistory: Bool = false) -> [Chat]? {
        let url = home.appendingPathComponent(folder).appendingPathComponent("conversation_summaries.db")
        let order = forHistory ? "" : "ORDER BY last_modified_time DESC LIMIT \(maximumChats)"
        return rows(in: url, """
            SELECT conversation_id, raw_summary FROM conversation_summaries
            WHERE length(raw_summary) BETWEEN 1 AND \(maximumSummarySize)
            \(order)
            """) { row in
            guard let id = string(row[0]), isChatID(id) else { return nil }
            let summary = summary(row[1], forHistory: forHistory)
            guard !forHistory || (summary.isListed && (summary.modifiedAt > 0 || summary.title != nil)) else { return nil }
            return Chat(id: id, summary: summary)
        }
    }

    static func summary(of chat: String, home: URL) -> Summary? {
        guard isChatID(chat) else { return nil }
        let url = home.appendingPathComponent(folder).appendingPathComponent("conversation_summaries.db")
        return rows(in: url, """
            SELECT raw_summary FROM conversation_summaries
            WHERE conversation_id = ?1 AND length(raw_summary) BETWEEN 1 AND \(maximumSummarySize)
            """, argument: chat) { summary($0[0]) }?.first
    }

    /// A chat is named by a UUID, which is also the name of its file.
    static func isChatID(_ id: String) -> Bool {
        id.count == 36 && UUID(uuidString: id) != nil
    }

    static func summary(_ bytes: [UInt8], forHistory: Bool = false) -> Summary {
        var result = Summary()
        var fromCLI = false
        var noninteractive = false
        for field in fields(bytes) {
            // Search keeps the title, time, folder, origin and visibility. Skip pending questions and status.
            if forHistory && ![1, 3, 10, 15, 17, 20, 22].contains(field.number) { continue }
            switch field.number {
            case 1: result.title = result.title ?? string(field.bytes)
            case 3: result.modifiedAt = time(field.bytes)
            case 5: result.runStatus = field.value
            case 8:
                // A waiting step: one that needs your approval or your answer before the agent goes on.
                result.isWaiting = true
                if result.question == nil, let step = part(1, of: field.bytes) { result.question = question(step) }
            case 10: result.askedAt = time(field.bytes)
            case 15:
                // What you did with the chat. A title you gave it replaces the one Antigravity wrote.
                var tags: Set<String> = []
                for note in fields(field.bytes) {
                    switch note.number {
                    case 1: result.title = string(note.bytes) ?? result.title
                    case 3: if let tag = string(note.bytes) { tags.insert(tag) }
                    case 4: if !forHistory && note.value != 0 { result.isListed = false }
                    case 7: result.viewedAt = time(note.bytes)
                    case 8: result.isMarkedUnread = note.value != 0
                    case 20: result.isListed = false
                    default: break
                    }
                }
                // Chats Antigravity starts by itself stay out of its list until you take one up.
                if tags.contains("proactive_chat") || (tags.contains("proactive") && !tags.contains("proactive_acted")) {
                    result.isListed = false
                }
            case 17:
                for item in fields(field.bytes) {
                    switch item.number {
                    case 5: if !item.bytes.isEmpty { result.isListed = false }
                    case 7: result.folder = result.folder ?? string(item.bytes).flatMap(folderName)
                    case 8: result.isListed = false
                    case 12: if fields(item.bytes).contains(where: { $0.number == 3 && $0.value != 0 }) { result.isListed = false }
                    case 16: if item.value != 0 { result.isListed = false }
                    case 25: noninteractive = item.value == 2 // InteractionMode.NON_INTERACTIVE
                    default: break
                    }
                }
            case 20: fromCLI = field.value == 17 // CortexTrajectorySource.CLI
            case 21: result.isBusyInBackground = field.value != 0
            // A side question, or a chat that only writes a commit message.
            case 22: if field.value == 22 || field.value == 23 { result.isListed = false }
            case 23: result.isKilled = field.value != 0
            case 28: result.stoppedOnError = field.value == 1
            case 30: result.hasRunningSubagents = field.value != 0
            default: break
            }
        }
        result.isNoninteractiveCLI = fromCLI && noninteractive
        return result
    }

    /// Whether Antigravity is running. Its agents run in a server it starts, which leaves a note of its
    /// process in the `daemon` folder.
    static func isOpen(home: URL) -> Bool {
        struct Note: Decodable { let pid: Int32 }
        let folder = home.appendingPathComponent(folder).appendingPathComponent("daemon")
        let notes = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.prefix(16)
        return notes.contains { url in
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65_536,
                  let data = try? Data(contentsOf: url),
                  let note = try? JSONDecoder().decode(Note.self, from: data), note.pid > 0 else { return false }
            return kill(note.pid, 0) == 0 || errno == EPERM
        }
    }

    // MARK: The newest turn

    struct Turn: Equatable {
        /// The newest message you sent.
        var request: String?
        /// What the agent told you since then, oldest first.
        var messages: [String] = []
    }

    static func latestTurn(of chat: String, home: URL) -> Turn? {
        guard isChatID(chat) else { return nil }
        let url = home.appendingPathComponent(folder).appendingPathComponent("conversations")
            .appendingPathComponent(chat).appendingPathExtension("db")
        // Steps 14, 15, 82 and 138 are your message, the agent's reply, a notice to you and a question to
        // you. Every other step is the agent's own work. Statuses 4 and 5 are steps it took back.
        guard let steps = rows(in: url, """
            SELECT step_payload FROM steps
            WHERE step_type IN (14, 15, 82, 138) AND status NOT IN (4, 5)
              AND length(step_payload) BETWEEN 1 AND \(maximumStepSize)
            ORDER BY idx DESC LIMIT \(maximumSteps)
            """, map: { $0[0] }) else { return nil }
        var turn = Turn()
        var length = 0
        for row in steps {
            let step = fields(row)
            if let input = step.first(where: { $0.number == 19 }) {
                turn.request = request(input.bytes)
                break
            }
            guard length < maximumText, let text = message(step) else { continue }
            turn.messages.insert(text, at: 0)
            length += text.count
        }
        return turn
    }

    /// Your message: what you typed, or the text among the things you attached.
    private static func request(_ input: [UInt8]) -> String? {
        let parts = fields(input)
        if let text = parts.first(where: { $0.number == 2 }).flatMap({ string($0.bytes) }) { return text }
        if let text = parts.first(where: { $0.number == 1 }).flatMap({ string($0.bytes) }) { return text }
        let items = parts.filter { $0.number == 3 }.compactMap { part(1, of: $0.bytes).flatMap(string) }
        return items.isEmpty ? nil : items.joined(separator: " ")
    }

    /// What a step says to you: the agent's reply, a notice or a question. A reply that only calls
    /// tools says nothing.
    private static func message(_ step: [CursorAgentStore.Field]) -> String? {
        for field in step {
            switch field.number {
            case 20: return (part(1, of: field.bytes) ?? part(8, of: field.bytes)).flatMap(string)
            case 94: return part(2, of: field.bytes).flatMap(string)
            case 154: return question(step)
            default: continue
            }
        }
        return nil
    }

    private static func question(_ step: [UInt8]) -> String? { question(fields(step)) }

    private static func question(_ step: [CursorAgentStore.Field]) -> String? {
        guard let asked = step.first(where: { $0.number == 154 }) else { return nil }
        let questions = fields(asked.bytes).filter { $0.number == 1 }.compactMap { part(1, of: $0.bytes).flatMap(string) }
        return questions.isEmpty ? nil : questions.joined(separator: "\n")
    }

    // MARK: Reading

    private static func fields(_ bytes: [UInt8]) -> [CursorAgentStore.Field] { CursorAgentStore.fields(bytes) }

    private static func part(_ number: Int, of bytes: [UInt8]) -> [UInt8]? {
        fields(bytes).first { $0.number == number && !$0.bytes.isEmpty }?.bytes
    }

    private static func string(_ bytes: [UInt8]) -> String? {
        guard let text = String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// A time is whole seconds and billionths of a second.
    private static func time(_ bytes: [UInt8]) -> Double {
        var seconds = 0.0
        for field in fields(bytes) {
            if field.number == 1 { seconds += Double(Int64(bitPattern: field.value)) }
            if field.number == 2 { seconds += Double(field.value) / 1_000_000_000 }
        }
        return seconds
    }

    private static func folderName(_ address: String) -> String? {
        guard let url = URL(string: address), url.isFileURL else { return nil }
        let name = url.lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// Decode each row before advancing so the raw bytes of the whole history never accumulate.
    private static func rows<Value>(in url: URL, _ sql: String, argument: String? = nil,
                                    map: ([[UInt8]]) -> Value?) -> [Value]? {
        guard FileManager.default.fileExists(atPath: url.path), let database = ReadOnlySQLite.open(url) else { return nil }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 60)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        if let argument {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, 1, argument, -1, transient) == SQLITE_OK else { return nil }
        }
        var result: [Value] = []
        var state = sqlite3_step(statement)
        while state == SQLITE_ROW {
            let row: [[UInt8]] = (0..<sqlite3_column_count(statement)).map { column in
                guard let bytes = sqlite3_column_blob(statement, column) else { return [] }
                return [UInt8](UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))))
            }
            if let value = map(row) { result.append(value) }
            state = sqlite3_step(statement)
        }
        return state == SQLITE_DONE ? result : nil
    }
}
