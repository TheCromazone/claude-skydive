import Darwin
import Foundation

/// Who is at the other end of a connection: a running program, named by its process number and when it started, so the
/// number being used again later does not count as the same one.
public enum Peer {
    /// Claude Code and Claude Desktop connect through our relay and start a new one each time they reconnect, so behind a
    /// relay it is the program that started it. Unknown ones each count as someone new.
    static func id(ofSocket c: Int32) -> String {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(c, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, let peer = Process(pid) else { return UUID().uuidString }
        if peer.name == "skydive-mcp", peer.parent > 1, let parent = Process(peer.parent) { return parent.id }
        return peer.id
    }

    public static func isRunning(_ id: String) -> Bool {
        guard let pid = id.split(separator: "@").first.flatMap({ pid_t($0) }) else { return false }
        return Process(pid)?.id == id
    }

    struct Process {
        let id: String, name: String, parent: pid_t
        init?(_ pid: pid_t) {
            var i = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &i, size) == size else { return nil }
            id = "\(pid)@\(i.pbi_start_tvsec).\(i.pbi_start_tvusec)"
            parent = pid_t(i.pbi_ppid)
            name = withUnsafeBytes(of: i.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }
}
