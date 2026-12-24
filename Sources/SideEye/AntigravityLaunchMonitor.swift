import Darwin
import Foundation

/// Capture a short-lived CLI owner independently of the four-second session scan. A chat's
/// desktop summary may not exist yet, so keep the observation until it can be matched to a turn.
final class AntigravityLaunchMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SideEye.antigravity-launches")
    private let home: URL
    private let owners: @Sendable (URL) -> AntigravityLaunches.Owners
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var observations: [String: AntigravityLaunches.Observation] = [:]
    private var retries: [String: DispatchWorkItem] = [:]
    private var enabled = false

    init(home: URL, owners: @escaping @Sendable (URL) -> AntigravityLaunches.Owners) {
        self.home = home
        self.owners = owners
    }

    deinit {
        for source in sources.values { source.cancel() }
        for retry in retries.values { retry.cancel() }
    }

    func setEnabled(_ active: Bool) {
        queue.sync {
            enabled = active
            if active {
                arm()
            } else {
                for source in sources.values { source.cancel() }
                sources.removeAll()
                for retry in retries.values { retry.cancel() }
                retries.removeAll()
                observations.removeAll()
            }
        }
    }

    /// Only a live lock can keep a chat in Working. An earlier sighting is evidence for the
    /// completion decision alone. A fresh owner supersedes any older sighting for that ID.
    func snapshot() -> (live: AntigravityLaunches.Owners, recent: [String: AntigravityLaunches.Observation]) {
        queue.sync {
            let live = capture()
            return (live, observations)
        }
    }

    private func arm() {
        // A new lock changes the presence directory. Resuming a chat may reuse the lock
        // without changing that directory, but writes to the CLI list or its journal.
        let root = home.appendingPathComponent(AntigravityLaunches.folder)
        for name in ["", "presence", "conversation_summaries.db", "conversation_summaries.db-wal"] where sources[name] == nil {
            let path = name.isEmpty ? root.path : root.appendingPathComponent(name).path
            let fd = open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            let removed: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: removed.union(.write), queue: queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self, self.enabled, let current = self.sources[name] else { return }
                if !current.data.isDisjoint(with: removed) {
                    self.sources.removeValue(forKey: name)?.cancel()
                }
                // SQLite removes and recreates its journal. The directory outlives it.
                if name.isEmpty || self.sources[name] == nil { self.arm() }
                self.changed(name)
            }
            sources[name] = source
            source.resume()
        }
    }

    private func changed(_ name: String) {
        // Coalesce bursts per file. A new lock must never delay a different chat's WAL
        // event, or vice versa. Every new lock gets an immediate check and a fresh retry
        // because creation can be reported before the first prompt or even before open returns.
        if name == "presence" { retries.removeValue(forKey: name)?.cancel() }
        guard retries[name] == nil else { return }
        capture()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.enabled else { return }
            self.retries[name] = nil
            self.capture()
        }
        retries[name] = work
        queue.asyncAfter(deadline: .now() + .milliseconds(30), execute: work)
    }

    @discardableResult
    private func capture() -> AntigravityLaunches.Owners {
        let live = owners(home)
        // Timestamp the completed observation. At the instant a new lock file is created
        // the CLI may still be recording the prompt, before we can even inspect its owner.
        let now = Date().timeIntervalSince1970
        for (id, owner) in live {
            observations[id] = AntigravityLaunches.Observation(owner: owner, observedAt: now)
        }
        observations = observations.filter { $0.value.observedAt >= now - 120 }
        return live
    }
}
