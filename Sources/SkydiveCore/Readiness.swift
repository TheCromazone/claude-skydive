import Foundation

/// Whether the app can work, in a form a script or another agent can read.
///
/// The app writes it to `readiness.json` in its own folder, because only the app itself can tell: macOS gives its
/// permissions to the app, not to the Terminal that asks. It never holds a key, a token, or anything seen, typed or said.
public struct Readiness: Codable, Equatable, Sendable {
    public enum Account: String, Codable, Sendable { case none, key, console }

    public var app: String
    public var macOS: String
    public var checked: Date
    public var accessibility: Bool
    public var screenRecording: Bool
    public var inputMonitoring: Bool
    public var account: Account
    /// Claude Code and Claude Desktop may connect.
    public var connections: Bool
    public var showMode: Bool
    /// The signature stays the same from build to build, so macOS keeps the permissions.
    public var stableSignature: Bool
    /// What stops it from working, with the fix. Empty when it is ready.
    public var problems: [String]
    /// Worth knowing, but nothing is wrong.
    public var notes: [String]

    public var isReady: Bool { problems.isEmpty }

    public init(app: String, macOS: String, checked: Date = .now, accessibility: Bool, screenRecording: Bool, inputMonitoring: Bool,
                account: Account, connections: Bool, showMode: Bool = false, stableSignature: Bool) {
        self.app = app; self.macOS = macOS; self.checked = checked
        self.accessibility = accessibility; self.screenRecording = screenRecording; self.inputMonitoring = inputMonitoring
        self.account = account; self.connections = connections; self.showMode = showMode; self.stableSignature = stableSignature
        let settings = "System Settings, Privacy & Security, "
        var problems: [String] = [], notes: [String] = []
        if !accessibility {
            problems.append("Claude Skydive may not use the mouse and keyboard. Turn it on in \(settings)\(SafetyPolicy.controlPane).")
        }
        if !screenRecording {
            problems.append("Claude Skydive may not see the screen. Turn it on in \(settings)Screen & System Audio Recording.")
        }
        if accessibility, !inputMonitoring {
            problems.append("Claude Skydive can’t notice you taking over. Turn it on in \(settings)Input Monitoring.")
        }
        if account == .none {
            if connections { notes.append("No account in the app itself, so only Claude Code and Claude Desktop can use it.") }
            else { problems.append("Claude is not connected. Sign in or add a key in the app’s Settings, Claude, or turn on Settings, Connect to use it from Claude Code or Claude Desktop.") }
        }
        if showMode { notes.append("Show mode is on: Claude draws and explains, and does not click or type.") }
        if !stableSignature {
            notes.append("This build has an ad hoc signature, so macOS forgets its permissions when it is built again. Run scripts/local-identity.sh once to keep them.")
        }
        self.problems = problems; self.notes = notes
    }

    public static func url(in folder: URL) -> URL { folder.appendingPathComponent("readiness.json") }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    public func json() -> Data { (try? Self.encoder.encode(self)) ?? Data() }

    /// Readable only by this user, like the rest of the folder.
    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try json().write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func read(from url: URL) -> Readiness? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url)).flatMap { try? d.decode(Readiness.self, from: $0) }
    }

    /// Everything but the time, to tell whether anything changed.
    public func same(as other: Readiness) -> Bool {
        var a = self, b = other
        a.checked = .distantPast; b.checked = .distantPast
        return a == b
    }
}

/// The check behind `--doctor`: what the app last found, in plain words or as JSON.
public enum Doctor {
    public struct Result: Codable, Equatable, Sendable {
        public var ready: Bool
        /// The app is open now, so `readiness` is current.
        public var running: Bool
        public var readiness: Readiness?
    }

    public static func result(_ r: Readiness?, running: Bool) -> Result {
        Result(ready: running && r?.isReady == true, running: running, readiness: r)
    }

    public static func json(_ result: Result) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return String(decoding: (try? e.encode(result)) ?? Data(), as: UTF8.self)
    }

    public static func text(_ result: Result) -> String {
        guard let r = result.readiness else {
            return result.running
                ? "Claude Skydive is open but did not answer, so it may be an older build. Quit it, open this one, then run this again."
                : "Claude Skydive has not been opened on this Mac yet. Open it once, then run this again."
        }
        func line(_ ok: Bool, _ what: String) -> String { (ok ? "  ✓ " : "  ✗ ") + what }
        var lines = ["Claude Skydive \(r.app) on macOS \(r.macOS)"]
        lines.append(line(r.accessibility, "\(SafetyPolicy.controlPane): use the mouse and keyboard"))
        lines.append(line(r.screenRecording, "Screen Recording: see the screen"))
        lines.append(line(r.inputMonitoring, "Input Monitoring: notice you taking over"))
        switch r.account {
        case .none: lines.append(line(r.connections, "Claude account: none"))
        case .key: lines.append(line(true, "Claude account: API key in your keychain"))
        case .console: lines.append(line(true, "Claude account: signed in with your browser"))
        }
        lines.append("  – Claude Code and Claude Desktop may connect: \(r.connections ? "yes" : "no")")
        if !r.problems.isEmpty { lines += ["", "To fix:"] + r.problems.map { "  • " + $0 } }
        if !r.notes.isEmpty { lines += ["", "Notes:"] + r.notes.map { "  • " + $0 } }
        lines.append("")
        if !result.running {
            lines.append("Claude Skydive is not open, so this is what it found when it last ran. Open it to check again.")
        } else {
            lines.append(r.isReady ? "Ready." : "Not ready yet.")
        }
        return lines.joined(separator: "\n")
    }
}
