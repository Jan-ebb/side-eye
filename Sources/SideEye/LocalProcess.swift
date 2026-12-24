import Darwin
import Foundation

/// Shared read-only process queries for the local providers.
enum LocalProcess {
    static func info(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, length) == length,
              info.pbi_uid == getuid(), info.pbi_status != SZOMB else { return nil }
        return info
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0, let end = buffer.firstIndex(of: 0) else { return nil }
        return String(decoding: buffer.prefix(end).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
