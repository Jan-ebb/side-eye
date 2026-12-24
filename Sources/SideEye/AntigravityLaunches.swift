import Darwin
import Foundation

/// A CLI run can come from an agent or a person. Match the process to its own chat using
/// the presence file it holds open. The file stays on disk after the process has exited.
enum AntigravityLaunches {
    static let folder = ".gemini/antigravity-cli"

    enum Owner: Equatable {
        case agent(startedAt: TimeInterval)
        case unverified
    }
    typealias Owners = [String: Owner]

    struct Observation {
        let owner: Owner
        let observedAt: TimeInterval
    }

    /// Keep a match after the CLI exits, but only for the same prompt. The reply changes the
    /// modification time, while the next prompt (possibly sent by a person) changes askedAt.
    static func agentTurns(in chats: [AntigravityStore.Chat], owners: Owners,
                           recent: [String: Observation], previous: [String: Double]) -> [String: Double] {
        var turns: [String: Double] = [:]
        for chat in chats where chat.summary.isNoninteractiveCLI && chat.summary.askedAt > 0 {
            let id = chat.id.lowercased()
            let askedAt = chat.summary.askedAt
            // A lock seen before this prompt cannot identify who sent it. A later manual
            // follow-up in the same chat must never inherit an earlier agent's match.
            let sighting = recent[id].flatMap { askedAt <= $0.observedAt ? $0.owner : nil }
            switch owners[id] ?? sighting {
            case .agent(let startedAt):
                if startedAt <= askedAt { turns[id] = askedAt }
            case .unverified: break
            case nil:
                if previous[id] == askedAt { turns[id] = askedAt }
            }
        }
        return turns
    }

    static func owners(home: URL) -> Owners {
        let directory = home.appendingPathComponent(folder + "/presence").path
        guard FileManager.default.fileExists(atPath: directory) else { return [:] }
        var result: Owners = [:]
        for pid in cliProcesses() {
            guard let process = LocalProcess.info(pid), LocalProcess.executablePath(pid)?.hasSuffix("/agy") == true else { continue }
            let ids = openChats(pid: pid, directory: directory)
            guard !ids.isEmpty else { continue }
            let verified = ids.count == 1 && hasAgentParent(process)
            guard let current = LocalProcess.info(pid), current.pbi_start_tvsec == process.pbi_start_tvsec,
                  current.pbi_start_tvusec == process.pbi_start_tvusec else { continue }
            let start = Double(process.pbi_start_tvsec) + Double(process.pbi_start_tvusec) / 1_000_000
            for id in ids {
                // Multiple owners or multiple open chats cannot identify a unique launcher.
                result[id] = verified && result[id] == nil ? .agent(startedAt: start) : .unverified
            }
        }
        return result
    }

    /// One snapshot of the current user's process names. Only inspect paths and descriptors
    /// for the relevant processes. No command arguments or environment variables are needed.
    private static func cliProcesses() -> [pid_t] {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
        var bytes = 0
        guard sysctl(&query, 4, nil, &bytes, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var entries = Array(repeating: kinfo_proc(), count: bytes / stride + 64)
        let status = entries.withUnsafeMutableBytes { buffer in
            bytes = buffer.count
            return sysctl(&query, 4, buffer.baseAddress, &bytes, nil, 0)
        }
        guard status == 0 else { return [] }
        return entries.prefix(bytes / stride).compactMap { entry in
            let agy = withUnsafeBytes(of: entry.kp_proc.p_comm) { $0.starts(with: "agy\0".utf8) }
            return agy ? entry.kp_proc.p_pid : nil
        }
    }

    private static func hasAgentParent(_ process: proc_bsdinfo) -> Bool {
        var child = process
        for _ in 0..<12 {
            let pid = pid_t(child.pbi_ppid)
            guard pid > 1, let parent = LocalProcess.info(pid), parent.pbi_start_tvsec <= child.pbi_start_tvsec,
                  let path = LocalProcess.executablePath(pid) else { return false }
            if isAgent(path) { return true }
            // Follow shell wrappers, but stop at a terminal job boundary, GUI or unknown launcher.
            guard ["sh", "zsh", "bash", "dash", "fish", "env"].contains((path as NSString).lastPathComponent),
                  parent.e_tdev == UInt32.max || parent.pbi_pgid == child.pbi_pgid else { return false }
            child = parent
        }
        return false
    }

    static func isAgent(_ path: String) -> Bool {
        // Case matters. The desktop applications are named Claude and Codex.
        let name = (path as NSString).lastPathComponent
        if ["claude", "codex", "cursor-agent", "gemini", "agy"].contains(name) { return true }
        // Claude Code's native installer also links directly to a numbered executable.
        return (path as NSString).deletingLastPathComponent.hasSuffix("/.local/share/claude/versions")
            && name.first?.isNumber == true
    }

    private static func openChats(pid: pid_t, directory: String) -> Set<String> {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
        guard needed > 0, needed <= 4_000_000 else { return [] }
        var descriptors = Array(repeating: proc_fdinfo(), count: needed / stride + 16)
        let used = descriptors.withUnsafeMutableBytes {
            Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)))
        }
        guard used > 0, used < descriptors.count * stride else { return [] }
        let prefix = directory + "/"
        var ids = Set<String>()
        for fd in descriptors.prefix(used / stride) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var file = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &file, size) == size else { continue }
            let path = withUnsafeBytes(of: &file.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard path.hasPrefix(prefix), path.hasSuffix(".lock") else { continue }
            let id = String(path.dropFirst(prefix.count).dropLast(5))
            if AntigravityStore.isChatID(id) { ids.insert(id.lowercased()) }
        }
        return ids
    }
}
