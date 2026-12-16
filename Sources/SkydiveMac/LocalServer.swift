import Darwin
import Foundation
import SkydiveCore

/// Listens on a private socket in the person's own Library folder. Nothing is reachable from the network,
/// and only programs running as the same user can connect. Each one still needs the person's approval.
public final class LocalServer: @unchecked Sendable {
    /// Gets who is connecting, from `Peer.id`.
    public typealias MakeSession = @Sendable (String) -> MCPSession
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var clients: [Int32: MCPSession] = [:]
    private let makeSession: MakeSession
    public var onClientCount: (@Sendable (Int) -> Void)?

    public static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ClaudeSkydive", isDirectory: true)
    }
    public static var socketPath: String { folder.appendingPathComponent("engine.sock").path }
    static let longestLine = 4_000_000

    public init(makeSession: @escaping MakeSession) { self.makeSession = makeSession }

    public var isRunning: Bool { lock.withLock { listener >= 0 } }

    public func start(path: String = LocalServer.socketPath) throws {
        guard !isRunning else { return }
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ActionError.failed("Couldn’t create the local connection.") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw ActionError.failed("The socket path is too long.") }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let old = umask(0o177)  // created readable by this user only, with no moment in between
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); throw ActionError.failed("Couldn’t start the local connection.") }
        lock.withLock { listener = fd }
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; return }
                guard let self else { close(c); return }
                self.serve(c)
            }
        }
    }

    public func stop(path: String = LocalServer.socketPath) {
        let (fd, all) = lock.withLock { () -> (Int32, [Int32: MCPSession]) in
            defer { listener = -1 }
            return (listener, clients)
        }
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
        unlink(path)
        for (c, s) in all { shutdown(c, SHUT_RDWR); Task { await s.stop() } }
    }

    /// Stops what every connected client is doing, without disconnecting it.
    public func haltAll() async { for s in lock.withLock({ Array(clients.values) }) { await s.stop() } }

    private func serve(_ c: Int32) {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { close(c); return }
        var on: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let session = makeSession(Peer.id(ofSocket: c))
        let n = lock.withLock { clients[c] = session; return clients.count }
        onClientCount?(n)

        let (lines, feed) = AsyncStream<String>.makeStream()
        let worker = Task {
            // Requests run in order.
            for await line in lines {
                guard let reply = await session.handle(line), var data = try? reply.encoded() else { continue }
                data.append(0x0A)
                Self.writeAll(c, data)
            }
        }
        Thread.detachNewThread { [weak self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 65536)
            reading: while true {
                let n = read(c, &chunk, chunk.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                buffer.append(contentsOf: chunk[0..<n])
                while let i = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...i)
                    if line.contains("\"notifications/cancelled\"") { Task { await session.cancel() } }  // must not wait its turn
                    else if !line.allSatisfy(\.isWhitespace) { feed.yield(line) }
                }
                if buffer.count > Self.longestLine { break reading }
            }
            feed.finish()
            Task {
                await session.stop()  // a client that goes away must not leave anything running or held down
                await worker.value
                let left = self?.lock.withLock { () -> Int in
                    self?.clients[c] = nil
                    return self?.clients.count ?? 0
                }
                close(c)
                self?.onClientCount?(left ?? 0)
            }
        }
    }

    private static func writeAll(_ c: Int32, _ data: Data) {
        data.withUnsafeBytes { buf in
            var sent = 0
            while sent < buf.count {
                let n = write(c, buf.baseAddress! + sent, buf.count - sent)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return }
                sent += n
            }
        }
    }
}
