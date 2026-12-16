// Connects an MCP client (Claude Desktop, Claude Code) to the running Claude Skydive app.
// It only passes bytes along; everything else, including the person's approval, happens in the app.
import AppKit
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("claude-skydive: " + message + "\n").utf8))
    exit(1)
}

let path = ProcessInfo.processInfo.environment["SKYDIVE_SOCKET"]
    ?? FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support/ClaudeSkydive/engine.sock"

func connectOnce() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8) + [0]
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if ok == 0 { return fd }
    close(fd)
    return nil
}

var fd = connectOnce()
if fd == nil, ProcessInfo.processInfo.environment["SKYDIVE_SOCKET"] == nil {
    // …/Claude Skydive.app/Contents/Helpers/skydive-mcp
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let app = me.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if app.pathExtension == "app" {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.arguments = ["--quiet"]
        NSWorkspace.shared.openApplication(at: app, configuration: config)
        for _ in 0..<50 where fd == nil { usleep(200_000); fd = connectOnce() }
    }
}
guard let fd else {
    fail("Can’t reach the app. Open Claude Skydive and turn on “Let Claude Desktop and Claude Code connect” in Settings.")
}
signal(SIGPIPE, SIG_IGN)

@Sendable func pump(_ from: Int32, _ to: Int32) {
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(from, &buf, buf.count)
        if n < 0, errno == EINTR { continue }
        if n <= 0 { return }
        var sent = 0
        while sent < n {
            let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + sent, n - sent) }
            if w < 0, errno == EINTR { continue }
            if w <= 0 { return }
            sent += w
        }
    }
}

// When the client closes its side, let the app finish answering before leaving.
Thread.detachNewThread { pump(STDIN_FILENO, fd); shutdown(fd, SHUT_WR) }
pump(fd, STDOUT_FILENO)
exit(0)
