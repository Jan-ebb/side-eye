import CryptoKit
import Foundation

/// What the model is shown about one chat when it sorts chats into projects.
struct ProjectHint: Sendable, Equatable {
    let id: String
    let app: String
    let folder: String?
    var repository: String?
    let title: String
    let summary: String?
}

/// What Side Eye has learned about projects, kept between launches so the cockpit groups at once.
struct ProjectMemory: Codable, Equatable {
    struct Chat: Codable, Equatable {
        var project: String
        /// A digest of the title and repository it was sorted by. A new title asks again.
        var basis: String
        var sorted: Date
    }

    /// The project the model put each chat without a folder in, by chat.
    var chats: [String: Chat] = [:]
    /// The GitHub owner of each folder's repository, by `ProjectSorter.key` of the folder's name, read
    /// once from the folder's git settings. Empty when it has none.
    var owners: [String: String] = [:]

    /// Every project the model has named, each once.
    var projects: [String] {
        var seen = Set<String>()
        return chats.values.map(\.project).sorted().filter { seen.insert(ProjectSorter.key($0)).inserted }
    }

    private enum CodingKeys: String, CodingKey { case chats, owners }

    init(chats: [String: Chat] = [:], owners: [String: String] = [:]) {
        self.chats = chats
        self.owners = owners
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        chats = (try? values.decode([String: Chat].self, forKey: .chats)) ?? [:]
        owners = (try? values.decode([String: String].self, forKey: .owners)) ?? [:]
    }
}

/// Sorts chats into the projects they belong to: a product, company or undertaking, across apps and
/// folders, so a Cursor chat and a Grok Bot chat about the same product sit with its repositories.
///
/// A folder settles its own project without the model: folders that share a name, such as "acme-api"
/// and "acme-web", go together, as does a repository whose GitHub owner names a project. The 2B model,
/// asked to name a folder's project, named whatever its newest chat was about. The model's part is the
/// chats with no folder, which it sorts into those projects, or names new ones for. What it said is
/// remembered, so grouping never waits for it: a chat it has not sorted yet sits under its app and
/// moves when the answer comes.
@MainActor
final class ProjectSorter: ObservableObject {
    typealias Ask = @Sendable ([ProjectHint], [String: [String]]) async -> [String: String]?

    /// Chats asked about at once. The model's numbered answers stay in order up to nine.
    nonisolated static let batchSize = 8
    /// Chat entries kept, newest first.
    nonisolated static let chatLimit = 400

    @Published private(set) var memory: ProjectMemory
    @Published private(set) var isSorting = false

    private let file: URL?
    private let ask: Ask
    private let isAvailable: () -> Bool
    private var latest: [Session] = []
    private var running = false
    /// When a chat whose answer could not be used is asked about again.
    private var retryAfter: [String: Date] = [:]

    init(file: URL? = ProjectSorter.defaultFile, isAvailable: @escaping () -> Bool, ask: @escaping Ask) {
        self.file = file
        self.ask = ask
        self.isAvailable = isAvailable
        memory = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(ProjectMemory.self, from: $0) } ?? ProjectMemory()
    }

    nonisolated static let defaultFile: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appending(path: "Side Eye/Projects.json")

    /// Sorting with the summary model, when summaries are on in Settings and the model is here.
    static func live(defaults: UserDefaults? = .standard) -> ProjectSorter {
        ProjectSorter(isAvailable: {
            (defaults?.bool(forKey: SessionSummaryProvider.preferenceKey) ?? false) && LocalSummaryEngine.isInstalled
        }, ask: { hints, known in
            await LocalSummaryEngine.shared.sortProjects(hints, known: known)
        })
    }

    // MARK: Looking up

    /// Each chat's project, by chat. A chat the model has not sorted, and that has no folder, has none.
    nonisolated static func assign(_ sessions: [Session], memory: ProjectMemory) -> [String: String] {
        let folders = folderProjects(sessions, memory: memory)
        let named = Array(Set(folders.values)).sorted()
        var assigned: [String: String] = [:]
        for session in sessions {
            if let folder = session.workspace {
                assigned[session.id] = folders[key(folder)]
            } else if let chat = memory.chats[session.id], chat.basis == basis(session) {
                assigned[session.id] = titled(session, canonical(chat.project, known: named) ?? chat.project, known: named)
            }
        }
        return assigned
    }

    /// The project of each folder among the chats, by `key` of the folder's name.
    nonisolated static func folderProjects(_ sessions: [Session], memory: ProjectMemory) -> [String: String] {
        var names: [String: String] = [:]
        var owners: [String: String] = [:]
        for session in sessions {
            guard let folder = session.workspace else { continue }
            let folderKey = key(folder)
            if names[folderKey] == nil { names[folderKey] = folder }
            if let owner = session.repository?.split(separator: "/").first.map(String.init) ?? memory.owners[folderKey],
               !owner.isEmpty {
                owners[folderKey] = owner
            }
        }
        // A first word of five letters or more that two folders share names their project.
        var families: [String: Int] = [:]
        for folder in names.values { if let word = firstWord(folder) { families[key(word), default: 0] += 1 } }
        var result: [String: String] = [:]
        for (folderKey, folder) in names {
            let others = names.filter { $0.key != folderKey }.map { pretty($0.value) } + memory.projects
            if let project = match(folder, among: others) {
                result[folderKey] = project
            } else if let owner = owners[folderKey], let project = match(owner, among: others) {
                result[folderKey] = project
            } else if let word = firstWord(folder), (families[key(word)] ?? 0) > 1 {
                result[folderKey] = pretty(word)
            } else {
                result[folderKey] = pretty(folder)
            }
        }
        // "acme-api" joined "Acme Web" before it was known that "acme-web" joins "Acme": follow such
        // chains to their end.
        for (folderKey, project) in result {
            var name = project
            for _ in 0..<3 { if let next = result[key(name)], key(next) != key(name) { name = next } else { break } }
            result[folderKey] = name
        }
        return result
    }

    private nonisolated static func firstWord(_ folder: String) -> String? {
        let words = folder.split { !$0.isLetter && !$0.isNumber }
        guard words.count > 1, let first = words.first, first.count >= 5 else { return nil }
        return String(first)
    }

    /// A folder's name as a project's: "side-eye" as "Side Eye"; one with capitals, such as "TwoNote", as written.
    nonisolated static func pretty(_ folder: String) -> String {
        let words = folder.split { $0 == "-" || $0 == "_" || $0 == " " || $0 == "." }.map(String.init)
        guard !words.isEmpty else { return folder }
        if folder.contains(where: \.isUppercase) { return words.joined(separator: " ") }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Lowercase letters and digits only: "Side Eye", "side-eye" and "SideEye" are one project.
    nonisolated static func key(_ name: String) -> String {
        String(String.UnicodeScalarView(name.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    /// The known project a name is, or starts with.
    nonisolated static func match(_ name: String, among projects: [String]) -> String? {
        let wanted = key(name)
        guard !wanted.isEmpty else { return nil }
        return projects.map { ($0, key($0)) }
            .filter { $0.1 == wanted || ($0.1.count >= 4 && wanted.hasPrefix($0.1)) }
            .max { $0.1.count < $1.1.count }?.0
    }

    /// What the model said, as a project name: a known one when it means one, nil when it names none.
    nonisolated static func canonical(_ answer: String?, known: [String]) -> String? {
        guard let answer else { return nil }
        let name = answer.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`.,:;!?-_ "))
        let empty: Set<String> = ["", "other", "others", "unknown", "none", "misc", "miscellaneous", "general", "na", "unsorted"]
        guard !empty.contains(key(name)), !Source.allCases.contains(where: { key($0.name) == key(name) }) else { return nil }
        // "Review Acme Branch" names a task in Acme: a known name inside the answer wins.
        let inside = known.filter { key($0).count >= 5 && key(name).contains(key($0)) }.max { key($0).count < key($1).count }
        return match(name, among: known) ?? inside ?? String(name.prefix(28))
    }

    /// A new name from the model gives way to a known project the chat's title names: a Grok Bot agent
    /// called "Chief of Staff · Acme" works for Acme, whatever the model calls it.
    nonisolated static func titled(_ session: Session, _ project: String, known: [String]) -> String {
        guard !known.contains(where: { key($0) == key(project) }) else { return project }
        let title = key(session.title)
        return known.filter { key($0).count >= 5 && title.contains(key($0)) }.max { key($0).count < key($1).count } ?? project
    }

    nonisolated static func basis(_ session: Session) -> String {
        let text = [session.title, session.repository ?? ""].joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The chats to show the model next: those without a folder it has not sorted, newest first.
    nonisolated static func due(_ sessions: [Session], in memory: ProjectMemory, now: Date = Date(),
                                retryAfter: [String: Date] = [:]) -> [Session] {
        sessions.filter {
            $0.workspace == nil && memory.chats[$0.id]?.basis != basis($0) && (retryAfter[$0.id] ?? .distantPast) <= now
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The projects to offer the model, each with the folders it covers, so it reuses their names.
    nonisolated static func known(_ sessions: [Session], memory: ProjectMemory) -> [String: [String]] {
        var known: [String: [String]] = [:]
        for project in memory.projects { known[project] = [] }
        let folders = folderProjects(sessions, memory: memory)
        var names: [String: String] = [:]
        for session in sessions { if let folder = session.workspace { names[key(folder)] = folder } }
        for (folderKey, project) in folders { known[project, default: []].append(names[folderKey] ?? folderKey) }
        return known.mapValues { Array(Set($0).sorted().prefix(6)) }
    }

    /// What one batch of answers teaches: each chat's project, named as a known one where it is one.
    nonisolated static func learning(_ answers: [String: String], for batch: [Session], into memory: ProjectMemory,
                                     known: [String], now: Date = Date()) -> (memory: ProjectMemory, unsorted: [String]) {
        var memory = memory
        var unsorted: [String] = []
        let known = known + memory.projects
        let named = batch.indices.map { canonical(answers[String($0 + 1)], known: known) }
        // One batch can name a product twice, "Acme" and "Acme API": the longer joins the shorter.
        let pool = known + named.compactMap { $0 }
        let merged = named.map { name in
            name.flatMap { name in
                pool.filter { key($0) != key(name) && key($0).count >= 4 && key(name).hasPrefix(key($0)) }
                    .min { key($0).count < key($1).count } ?? name
            }
        }
        for (index, session) in batch.enumerated() {
            guard let project = merged[index].map({ titled(session, $0, known: known) }) else {
                unsorted.append(session.id)
                continue
            }
            memory.chats[session.id] = .init(project: project, basis: basis(session), sorted: now)
        }
        if memory.chats.count > chatLimit {
            let kept = memory.chats.sorted { $0.value.sorted > $1.value.sorted }.prefix(chatLimit)
            memory.chats = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        return (memory, unsorted)
    }

    // MARK: Sorting

    /// Reads the owners of new folders, then asks the model about any chat it has not sorted. Cheap to
    /// call on every change: with nothing new it does nothing, and it never runs twice at once.
    func sort(_ sessions: [Session]) {
        latest = sessions
        guard !running else { return }
        let folders = Self.unreadOwners(sessions, memory: memory)
        let due = isAvailable() ? Self.due(sessions, in: memory, retryAfter: retryAfter) : []
        guard !folders.isEmpty || !due.isEmpty else { return }
        running = true
        isSorting = !due.isEmpty
        Task { await self.work(folders: folders, batch: Array(due.prefix(Self.batchSize))) }
    }

    /// Claude Code chats' folders whose repository owner has not been read.
    private nonisolated static func unreadOwners(_ sessions: [Session], memory: ProjectMemory) -> [String: String] {
        var folders: [String: String] = [:]
        for session in sessions {
            guard let folder = session.workspace, session.repository == nil, memory.owners[key(folder)] == nil,
                  let directory = directory(of: session) else { continue }
            folders[key(folder)] = directory
        }
        return folders
    }

    private func work(folders: [String: String], batch: [Session]) async {
        if !folders.isEmpty {
            let owners = await Task.detached(priority: .utility) {
                folders.mapValues { GitRemote.repository(at: URL(fileURLWithPath: $0))?.split(separator: "/").first.map(String.init) ?? "" }
            }.value
            memory.owners.merge(owners) { _, new in new }
            save()
        }
        guard !batch.isEmpty else {
            running = false
            isSorting = false
            return
        }
        let known = Self.known(latest, memory: memory)
        let hints = batch.map(Self.hint)
        let ask = self.ask
        let answers = await Task.detached(priority: .utility) { await ask(hints, known) }.value
        let now = Date()
        running = false
        isSorting = false
        guard let answers else {
            // The model could not be asked. These wait a while, and the rest with them.
            for session in batch { retryAfter[session.id] = now.addingTimeInterval(300) }
            return
        }
        let (learned, unsorted) = Self.learning(answers, for: batch, into: memory, known: Array(known.keys), now: now)
        for id in unsorted { retryAfter[id] = now.addingTimeInterval(3_600) }
        if learned != memory {
            memory = learned
            save()
        }
        sort(latest)
    }

    private nonisolated static func directory(of session: Session) -> String? {
        switch session.route {
        case .claude(_, let path, _), .claudeBackground(_, let path): path
        default: nil
        }
    }

    private nonisolated static func hint(_ session: Session) -> ProjectHint {
        ProjectHint(id: session.id, app: session.source.name, folder: session.workspace,
                    repository: session.repository, title: session.title, summary: session.stateSummary)
    }

    private func save() {
        guard let file, let data = try? JSONEncoder().encode(memory) else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// A git repository's GitHub-style "owner/name", read from its remote.
enum GitRemote {
    /// "owner/name" from a remote's address: https://github.com/owner/name.git, git@github.com:owner/name.
    static func repository(fromURL text: String) -> String? {
        var path = text.trimmingCharacters(in: .whitespaces)
        if let scheme = path.range(of: "://") {
            path = String(path[scheme.upperBound...])
            guard let slash = path.firstIndex(of: "/") else { return nil }
            path = String(path[path.index(after: slash)...])
        } else if let colon = path.firstIndex(of: ":") {
            path = String(path[path.index(after: colon)...])
        } else {
            return nil
        }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        return parts.suffix(2).joined(separator: "/")
    }

    /// The origin remote of the repository at a folder, or of the one a worktree belongs to.
    static func repository(at folder: URL) -> String? {
        let dotGit = folder.appending(path: ".git")
        var gitDirectory = dotGit
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        if !isDirectory.boolValue {
            // A worktree: ".git" names its own folder inside the main repository's, which keeps the remotes.
            guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                  let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
            let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            let own = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL
            if let common = try? String(contentsOf: own.appending(path: "commondir"), encoding: .utf8) {
                gitDirectory = URL(fileURLWithPath: common.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: own)
                    .standardizedFileURL
            } else {
                gitDirectory = own
            }
        }
        guard let config = try? String(contentsOf: gitDirectory.appending(path: "config"), encoding: .utf8) else { return nil }
        return remote(inConfig: config)
    }

    /// The origin's address in a git config, else the first remote's.
    static func remote(inConfig config: String) -> String? {
        var section = ""
        var urls: [(remote: String, url: String)] = []
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                section = line
            } else if section.hasPrefix("[remote "), line.hasPrefix("url") {
                let value = line.split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                urls.append((section, value))
            }
        }
        let chosen = urls.first { $0.remote == "[remote \"origin\"]" } ?? urls.first
        return chosen.flatMap { repository(fromURL: $0.url) }
    }
}
