import Foundation

final class SessionScanner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SideEye.session-scanner", qos: .utility)
    private let codex = CodexProvider()
    private let claude = ClaudeProvider()
    private let desktop = DesktopProvider()
    private let summaries = SessionSummaryProvider()
    private var timer: DispatchSourceTimer?
    private var latestSnapshot: [Session] = []
    private var summaryUpdateQueued = false
    private let receive: @MainActor ([Session]) -> Void
    private let receiveSummaries: @MainActor ([Session]) -> Void
    private let receiveGrokAgents: @MainActor ([GrokAgent]) -> Void

    init(receive: @escaping @MainActor ([Session]) -> Void,
         receiveSummaries: @escaping @MainActor ([Session]) -> Void,
         receiveGrokAgents: @escaping @MainActor ([GrokAgent]) -> Void = { _ in }) {
        self.receive = receive
        self.receiveSummaries = receiveSummaries
        self.receiveGrokAgents = receiveGrokAgents
        summaries.observeUpdates { [weak self] in self?.queueSummaryUpdate() }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(4), leeway: .milliseconds(650))
        timer.setEventHandler { [weak self] in self?.scan() }
        self.timer = timer
        timer.resume()
    }

    func refresh() {
        queue.async { [weak self] in self?.scan() }
    }

    /// The sidebar opened or closed. While it is open every chat's summary is kept current; opening it
    /// scans at once, so the list and its summaries are fresh by the time it has drawn.
    func setWatching(_ watching: Bool) {
        summaries.setWatching(watching)
        if watching { refresh() }
    }

    func shutdown() async {
        timer?.cancel()
        queue.async { [self] in desktop.antigravityLaunches.setEnabled(false) }
        await summaries.shutdown()
    }

    private func scan() {
        let defaults = UserDefaults.standard
        desktop.antigravityLaunches.setEnabled(Source.antigravity.isEnabled(in: defaults))
        let includesAutomation = defaults.bool(forKey: SessionStore.automationRunsPreferenceKey)
        let includesSubchats = defaults.bool(forKey: SessionStore.subchatsPreferenceKey)
        let codexSessions: [Session]
        if Source.codex.isEnabled(in: defaults) {
            codexSessions = codex.scan(includeAutomationRuns: includesAutomation)
        } else {
            codex.suspend()
            codexSessions = []
        }
        let claudeSessions = Source.claude.isEnabled(in: defaults) ? claude.scan() : []
        latestSnapshot = codexSessions.filter { includesAutomation || $0.isAutomationRun != true }
            + claudeSessions.filter { includesSubchats || $0.isSubchat != true } + desktop.scan()
        let snapshot = summaries.annotate(latestSnapshot)
        let grokAgents = desktop.grokAgents
        DispatchQueue.main.async { [receive, receiveGrokAgents] in
            receiveGrokAgents(grokAgents)
            receive(snapshot)
        }
    }

    private func queueSummaryUpdate() {
        queue.async { [weak self] in
            guard let self, !self.summaryUpdateQueued else { return }
            self.summaryUpdateQueued = true
            self.queue.asyncAfter(deadline: .now() + .milliseconds(90)) { [weak self] in
                guard let self else { return }
                self.summaryUpdateQueued = false
                let snapshot = self.summaries.cachedSummaries(for: self.latestSnapshot)
                DispatchQueue.main.async { [receiveSummaries = self.receiveSummaries] in
                    receiveSummaries(snapshot)
                }
            }
        }
    }
}
