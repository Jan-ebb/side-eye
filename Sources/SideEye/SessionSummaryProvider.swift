import Foundation

/// Schedules bounded local reads and generation without delaying discovery or UI updates.
final class SessionSummaryProvider: @unchecked Sendable {
    static let preferenceKey = "useLocalModelForNextSteps"

    private struct Key: Hashable, Sendable {
        let id: String
        let activity: String
        let status: SessionStatus
        let includeTranscript: Bool
    }

    private struct Work: Sendable {
        let key: Key
        let session: Session
    }

    private struct Cached {
        var text: String?
        let evidenceHash: Int
        let generated: Bool
        /// Whether the model has had its say on this evidence, with a sentence or with nothing usable.
        let settled: Bool
        /// How many looks in a row found the same evidence and nothing new to show.
        var quietLooks = 0
        var refreshAfter: Date
    }

    private let defaults: UserDefaults
    private let reader: SessionEvidenceReader
    private let engine = LocalSummaryEngine.shared
    private let lock = NSLock()
    private var activeKeys = Set<Key>()
    private var cache: [Key: Cached] = [:]
    private var pending: [Work] = []
    private var inFlight: Key?
    private var workerRunning = false
    private var stopped = false
    private var watching = false
    private var updateHandler: (@Sendable () -> Void)?

    init(defaults: UserDefaults = .standard,
         reader: SessionEvidenceReader = SessionEvidenceReader(home: FileManager.default.homeDirectoryForCurrentUser,
                                                               codexHome: CodexProvider.defaultHome)) {
        self.defaults = defaults
        self.reader = reader
    }

    func observeUpdates(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { updateHandler = handler }
    }

    /// Whether someone is looking at the list. A chat that is still working changes every few seconds,
    /// and writing a new sentence for each change kept the model busy, and in memory, for as long as any
    /// agent ran. Nobody reads those sentences while the sidebar is closed.
    func setWatching(_ value: Bool) {
        lock.withLock { watching = value }
    }

    /// A chat that has finished or is waiting gets its sentence at once: a nudge shows it, and it is what
    /// the list leads with. A chat that is working or idle gets one when it turns up, so the list has
    /// something to show the moment it opens, and a newer one only while the list is open.
    static func summarizesNow(_ status: SessionStatus, watching: Bool, hasSentence: Bool) -> Bool {
        watching || status == .ready || status == .needsInput || !hasSentence
    }

    /// Whether the model is asked. The same evidence gets the same answer, so it is asked about once.
    /// Asking again each time kept the model running, and in memory, for as long as one chat had an
    /// answer that could not be shown.
    static func asksModel(sameEvidence: Bool, settled: Bool, mayReadTranscript: Bool) -> Bool {
        !(sameEvidence && (settled || !mayReadTranscript))
    }

    /// How long until a chat is looked at again. A chat that is working changes all the time, and how
    /// often it gets a new sentence follows how long the model took over the last one, so that writing
    /// them takes about a twentieth of the time on any Mac: every 12 seconds where the model answers in
    /// half a second, every minute where it needs three. Any other chat is looked at less and less often
    /// while nothing about it changes: a new message makes it a new entry, which starts over.
    static func refreshDelay(_ status: SessionStatus, quietLooks: Int, modelSeconds: TimeInterval = 0) -> TimeInterval {
        let first: TimeInterval = status == .working || status == .needsInput ? 12 : 30
        guard status != .working else { return min(max(first, modelSeconds * 20), 120) }
        return min(first * pow(2, Double(min(max(quietLooks, 0), 8))), 480)
    }

    private var transcriptEnabled: Bool {
        defaults.bool(forKey: Self.preferenceKey) && LocalSummaryEngine.isInstalled
    }

    func annotate(_ sessions: [Session]) -> [Session] {
        let includeTranscript = transcriptEnabled
        let grokMainOnly = defaults.bool(forKey: "grokMainAgentsOnly")
        let mainGrokIDs = Set(defaults.stringArray(forKey: "grokMainAgentIDs") ?? [])
        let now = Date()
        let (annotated, startWorker) = lock.withLock {
            let work = sessions.compactMap { session -> Work? in
                guard session.detail != Session.linkDetail, session.status != .unknown else {
                    return nil
                }
                if session.source == .grok, grokMainOnly, !mainGrokIDs.contains(session.id) { return nil }
                let key = Self.key(for: session, includeTranscript: includeTranscript)
                return Work(key: key, session: session)
            }
            activeKeys = Set(work.map(\.key))
            carryWorkingSentences(to: work)
            cache = cache.filter { activeKeys.contains($0.key) }
            pending = stopped ? [] : work.filter {
                Self.summarizesNow($0.session.status, watching: watching, hasSentence: cache[$0.key] != nil)
                    && $0.key != inFlight && (cache[$0.key]?.refreshAfter ?? .distantPast) <= now
            }.sorted {
                let lhs = Self.priority($0.session.status)
                let rhs = Self.priority($1.session.status)
                if lhs != rhs { return lhs < rhs }
                return $0.session.updatedAt > $1.session.updatedAt
            }

            let annotated = applyingCache(to: sessions, includeTranscript: includeTranscript)
            let startWorker = !pending.isEmpty && !workerRunning
            if startWorker { workerRunning = true }
            return (annotated, startWorker)
        }
        if startWorker {
            Task.detached(priority: .utility) { [weak self] in await self?.run() }
        }
        return annotated
    }

    /// Each new message gives a working chat a new entry. Its sentence moves to that entry, to be shown
    /// until a newer one is written, instead of the line going blank with every message. It is due for a
    /// new look at once, which it gets when the list is open.
    private func carryWorkingSentences(to work: [Work]) {
        let fresh = work.filter { $0.key.status == .working && cache[$0.key] == nil }
        guard !fresh.isEmpty else { return }
        var earlier: [String: Cached] = [:]
        for (key, value) in cache where key.status == .working && !activeKeys.contains(key) {
            earlier[key.id + (key.includeTranscript ? ":transcript" : "")] = value
        }
        for item in fresh {
            guard var value = earlier[item.key.id + (item.key.includeTranscript ? ":transcript" : "")] else { continue }
            value.quietLooks = 0
            value.refreshAfter = .distantPast
            cache[item.key] = value
        }
    }

    func cachedSummaries(for sessions: [Session]) -> [Session] {
        let includeTranscript = transcriptEnabled
        return lock.withLock { applyingCache(to: sessions, includeTranscript: includeTranscript) }
    }

    private func applyingCache(to sessions: [Session], includeTranscript: Bool) -> [Session] {
        sessions.map { session in
            var annotated = session
            annotated.stateSummary = cache[Self.key(for: session, includeTranscript: includeTranscript)]?.text
            return annotated
        }
    }

    private static func key(for session: Session, includeTranscript: Bool) -> Key {
        Key(id: session.id, activity: session.activityID ?? String(session.updatedAt.timeIntervalSince1970),
            status: session.status, includeTranscript: includeTranscript)
    }

    func generatedCount(in sessions: [Session]) -> Int {
        let ids = Set(sessions.map(\.id))
        return lock.withLock { cache.filter { ids.contains($0.key.id) && $0.value.generated }.count }
    }

    func shutdown() async {
        lock.withLock {
            stopped = true
            activeKeys.removeAll()
            pending.removeAll()
            cache.removeAll()
            updateHandler = nil
        }
        await engine.shutdown()
    }

    private func run() async {
        while let work = dequeue() {
            await resolve(work)
            lock.withLock { inFlight = nil }
        }
    }

    private func dequeue() -> Work? {
        lock.withLock {
            guard !stopped, !pending.isEmpty else {
                workerRunning = false
                return nil
            }
            let work = pending.removeFirst()
            inFlight = work.key
            return work
        }
    }

    private func resolve(_ work: Work) async {
        let mayReadTranscript = work.key.includeTranscript && defaults.bool(forKey: Self.preferenceKey)
        let evidence = reader.read(work.session, includeTranscript: mayReadTranscript)
        let fingerprint = Self.fingerprint(of: evidence)
        let previous = lock.withLock { cache[work.key] }
        let status = work.session.status
        let sameEvidence = previous?.evidenceHash == fingerprint
        let quietLooks = sameEvidence ? (previous?.quietLooks ?? 0) + 1 : 0
        let quietRefresh = Date().addingTimeInterval(Self.refreshDelay(status, quietLooks: quietLooks))

        if var previous, !Self.asksModel(sameEvidence: sameEvidence, settled: previous.settled,
                                         mayReadTranscript: mayReadTranscript) {
            previous.quietLooks = quietLooks
            previous.refreshAfter = quietRefresh
            save(previous, for: work.key)
            return
        }

        let hasEvidence = evidence.latestRequest != nil || evidence.latestOutcome != nil ||
            evidence.pendingAction != nil || evidence.activityContext != nil
        let fallback = Self.fallback(for: work.session, evidence: evidence)
        guard hasEvidence else {
            save(Cached(text: previous?.text ?? fallback, evidenceHash: fingerprint, generated: previous?.generated ?? false,
                        settled: false, quietLooks: quietLooks, refreshAfter: quietRefresh), for: work.key)
            return
        }

        if let fallback, previous?.text == nil {
            save(Cached(text: fallback, evidenceHash: fingerprint, generated: false, settled: false,
                        quietLooks: quietLooks, refreshAfter: quietRefresh), for: work.key)
        }
        let active = lock.withLock { activeKeys.contains(work.key) && !stopped }
        let asked = Date()
        let answer = mayReadTranscript && active
            ? await engine.summarize(status: status, title: work.session.title, evidence: evidence)
            : .unavailable
        let next = Date().addingTimeInterval(
            Self.refreshDelay(status, quietLooks: 0, modelSeconds: Date().timeIntervalSince(asked)))
        switch answer {
        case .sentence(let summary):
            save(Cached(text: summary, evidenceHash: fingerprint, generated: true, settled: true, refreshAfter: next),
                 for: work.key)
        case .nothing:
            save(Cached(text: fallback, evidenceHash: fingerprint, generated: false, settled: true, refreshAfter: next),
                 for: work.key)
        case .unavailable:
            // The model is asked again, but less and less often while it stays out of reach.
            save(Cached(text: fallback, evidenceHash: fingerprint, generated: false, settled: false,
                        quietLooks: quietLooks,
                        refreshAfter: Date().addingTimeInterval(Self.refreshDelay(status, quietLooks: quietLooks))),
                 for: work.key)
        }
    }

    private func save(_ value: Cached, for key: Key) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard activeKeys.contains(key), !stopped else { return nil }
            let changed = cache[key]?.text != value.text
            cache[key] = value
            return changed ? updateHandler : nil
        }
        handler?()
    }

    private static func fingerprint(of evidence: SessionEvidence) -> Int {
        var hasher = Hasher()
        hasher.combine(evidence.latestRequest)
        hasher.combine(evidence.latestOutcome)
        hasher.combine(evidence.pendingAction)
        hasher.combine(evidence.activityContext)
        return hasher.finalize()
    }

    private static func priority(_ status: SessionStatus) -> Int {
        switch status {
        case .needsInput: 0
        case .ready: 1
        case .working: 2
        case .idle: 3
        case .unknown: 4
        }
    }

    private static func fallback(for session: Session, evidence: SessionEvidence) -> String? {
        if let action = sentence(evidence.pendingAction) { return action }
        if let activity = sentence(evidence.activityContext) { return activity }
        switch session.status {
        case .working:
            if let request = sentence(evidence.latestRequest), request.count <= 95 {
                return "Working on the request “" + request.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")) + "”."
            }
            let topic = String(session.title.prefix(72)) + (session.title.count > 72 ? "…" : "")
            return session.source.name + " is working on “" + topic + "”."
        case .ready:
            return "Open the chat to review its latest update."
        case .needsInput:
            return "Open the chat to respond to its pending request."
        case .idle, .unknown:
            return nil
        }
    }

    private static func sentence(_ input: String?) -> String? {
        guard let input else { return nil }
        let text = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty, text.count <= 145 else { return nil }
        return text.hasSuffix(".") || text.hasSuffix("?") || text.hasSuffix("!") ? text : text + "."
    }
}
