import Foundation
import SkydiveCore

/// Browser sign-in to the Claude Console through Anthropic's own command-line tool, `ant`, so no API key is needed.
///
/// `ant` runs the sign-in and keeps it. It gets a folder that only this app uses, so signing in here never changes
/// which account Claude Code or any other tool uses. This app asks `ant` for a short-lived token when it needs one,
/// holds it in memory only, and never reads the folder's files.
public actor ConsoleSignIn {
    public enum Problem: Error, Equatable { case toolMissing, notFinished }

    public static let installCommand = "brew install anthropics/tap/ant"
    public static var usualPlaces: [URL] {
        ["/opt/homebrew/bin/ant", "/usr/local/bin/ant", NSHomeDirectory() + "/go/bin/ant"].map { URL(fileURLWithPath: $0) }
    }

    private let folder: URL
    private let places: [URL]
    private var tool: URL?
    private var cached: (token: String, at: ContinuousClock.Instant)?
    private var login: Process?

    public init(folder: URL? = nil, places: [URL]? = nil) {
        self.folder = folder ?? URL.applicationSupportDirectory.appendingPathComponent("ClaudeSkydive/sign-in", isDirectory: true)
        self.places = places ?? Self.usualPlaces
    }

    /// Whether a sign-in may exist. Looks at file names only, so people who use a key never wait for the tool.
    private var hasStore: Bool {
        !((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("credentials").path)) ?? []).isEmpty
    }

    /// A token for the next request, or nil when nobody is signed in. `fresh` skips the copy in memory.
    public func token(fresh: Bool = false) async -> String? {
        guard hasStore else { cached = nil; return nil }
        if !fresh, let c = cached, ContinuousClock.now - c.at < .seconds(240) { return c.token }
        cached = nil
        guard let tool = await findTool(), let out = await run(tool, ["auth", "print-credentials", "--access-token"]), out.ok else { return nil }
        let t = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Exactly one plain word: anything else is a message, not a token, and must not go into a header.
        guard t.count > 20, t.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), !t.hasPrefix("{") else { return nil }
        cached = (t, .now)
        return t
    }

    /// Opens the browser and returns once the person has approved there.
    public func signIn() async throws {
        guard let tool = await findTool() else { throw Problem.toolMissing }
        cancel()
        _ = await run(tool, ["auth", "login"], isLogin: true)
        guard await token(fresh: true) != nil else { throw Problem.notFinished }
    }

    public func cancel() {
        login?.terminate()
        login = nil
    }

    public func signOut() async -> Bool {
        cached = nil
        guard hasStore else { return true }
        guard let tool = await findTool() else { return false }
        _ = await run(tool, ["auth", "logout"])
        return await token(fresh: true) == nil
    }

    /// Apache Ant, the Java build tool, has the same name. Only Anthropic's tool reports credentials.
    private func findTool() async -> URL? {
        if let tool, FileManager.default.isExecutableFile(atPath: tool.path) { return tool }
        tool = nil
        for p in places where FileManager.default.isExecutableFile(atPath: p.path) {
            if let out = await run(p, ["auth", "status"]), out.text.contains("Credentials") { tool = p; return p }
        }
        return nil
    }

    private func run(_ tool: URL, _ arguments: [String], isLogin: Bool = false) async -> (ok: Bool, text: String)? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let p = Process(), out = Pipe(), input = Pipe()
        p.executableURL = tool
        p.arguments = arguments
        p.currentDirectoryURL = folder
        // A short list on purpose: a key or profile set for other tools must not leak in here.
        let mine = ProcessInfo.processInfo.environment
        var env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "ANTHROPIC_CONFIG_DIR": folder.path]
        for k in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] { env[k] = mine[k] }
        p.environment = env
        p.standardInput = input
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        if isLogin { login = p }
        let result: (ok: Bool, text: String)? = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                do { try p.run() } catch { return c.resume(returning: nil) }
                if !isLogin { DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } } }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                withExtendedLifetime(input) {}
                c.resume(returning: (p.terminationStatus == 0, String(decoding: data, as: UTF8.self)))
            }
        }
        if isLogin, login === p { login = nil }
        return result
    }
}
