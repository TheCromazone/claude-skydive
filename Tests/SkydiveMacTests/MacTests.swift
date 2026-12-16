import AppKit
import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveMac

/// Answers HTTP requests on this Mac only, so the real client can be tested without the internet.
final class LocalHTTP: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var _requests: [String] = []
    var requests: [String] { lock.withLock { _requests } }

    init(_ replies: [[(String, Double)]]) {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); a.sin_port = 0
        var n = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(s, $0, n); _ = listen(s, 8); _ = getsockname(s, $0, &n) } }
        fd = s
        port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread { [self] in
            for parts in replies {
                let c = accept(s, nil, nil)
                guard c >= 0 else { return }
                var on: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                var data = Data(), buf = [UInt8](repeating: 0, count: 65536)
                while true {
                    let r = read(c, &buf, buf.count)
                    if r <= 0 { break }
                    data.append(contentsOf: buf[0..<r])
                    let text = String(decoding: data, as: UTF8.self)
                    if let h = text.range(of: "\r\n\r\n"), let l = text.range(of: "content-length: ", options: .caseInsensitive),
                       let length = Int(text[l.upperBound...].prefix { $0.isNumber }), text[h.upperBound...].utf8.count >= length { break }
                }
                lock.withLock { _requests.append(String(decoding: data, as: UTF8.self)) }
                for (p, wait) in parts { if wait > 0 { Thread.sleep(forTimeInterval: wait) }; _ = p.withCString { write(c, $0, strlen($0)) } }
                close(c)
            }
        }
    }
    deinit { close(fd) }
    var url: URL { URL(string: "http://127.0.0.1:\(port)/v1/messages")! }
}

@Suite struct Client {
    static let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n"
    static func event(_ json: String) -> String { "event: x\r\ndata: \(json)\r\n\r\n" }

    @Test func streamsEventsAsTheyArrive() async throws {
        let server = LocalHTTP([[(Self.head + Self.event(#"{"type":"message_start"}"#), 0), (#"data: {"type":"content_block_de"#, 0.05), (#"lta","text":"é🪂"}"# + "\n\n", 0.35), (Self.event(#"{"type":"message_stop"}"#), 0)]])
        let client = AnthropicClient(endpoint: server.url) { _ in .key(" sk-test \n") }
        let began = ContinuousClock.now
        var seen: [(String, Double)] = [], text = ""
        for try await e in client.stream(ModelRequest.build(config: FlightConfig(), messages: [["role": "user", "content": "hi"]])) {
            seen.append((e["type"]!.string!, (ContinuousClock.now - began).seconds))
            text += e["text"]?.string ?? ""
        }
        #expect(seen.map(\.0) == ["message_start", "content_block_delta", "message_stop"] && text == "é🪂")
        #expect(seen[0].1 < 0.3, "first event waited for the rest: \(seen[0].1)")
        let r = server.requests[0].lowercased()
        #expect(r.contains("x-api-key: sk-test\r\n") && r.contains("anthropic-version: 2026-10-21") && r.contains("anthropic-beta: server-side-fallback-2026-07-01"))
        #expect(r.contains("computer_toolset_20260801") && r.contains(#""stream":true"#))
    }
    @Test func reportsAPIErrors() async {
        let body = #"{"type":"error","error":{"type":"rate_limit_error","message":"Slow down"}}"#
        let server = LocalHTTP([[("HTTP/1.1 429 Too Many Requests\r\nretry-after: 7\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n" + body, 0)]])
        do {
            for try await _ in AnthropicClient(endpoint: server.url, credential: { _ in .key("k") }).stream(ModelRequest(body: [:], betas: [])) {}
            Issue.record("no error")
        } catch { #expect(error as? ModelError == .api(status: 429, type: "rate_limit_error", message: "Slow down", retryAfter: 7)) }
    }
    @Test func needsAKeyAndAConnection() async {
        func failure(_ c: AnthropicClient) async -> ModelError? {
            do { for try await _ in c.stream(ModelRequest(body: [:], betas: [])) {}; return nil } catch { return error as? ModelError }
        }
        #expect(await failure(AnthropicClient { _ in .key("  ") }) == .notConnected)
        if case .network = await failure(AnthropicClient(endpoint: URL(string: "http://127.0.0.1:1/")!) { _ in .key("k") }) {} else { Issue.record("expected a network error") }
    }
}

@Suite struct SigningIn {
    static let refused = #"{"type":"error","error":{"type":"authentication_error","message":"expired"}}"#
    static let no = "HTTP/1.1 401 Unauthorized\r\ncontent-length: \(refused.utf8.count)\r\nconnection: close\r\n\r\n" + refused

    /// A stand-in for Anthropic's `ant`, following its documented commands.
    func fakeTool(_ dir: URL, apache: Bool = false) throws -> URL {
        let u = dir.appendingPathComponent("ant")
        try (apache ? "#!/bin/sh\necho 'Buildfile: build.xml does not exist!'; exit 1\n" : """
        #!/bin/sh
        S="$ANTHROPIC_CONFIG_DIR/credentials"; N="$ANTHROPIC_CONFIG_DIR/n"
        [ -n "$ANTHROPIC_API_KEY$ANTHROPIC_AUTH_TOKEN$ANTHROPIC_PROFILE" ] && exit 9
        case "$*" in
          "auth status") echo "Credentials" ;;
          "auth login") echo "paste the code here"; mkdir -p "$S"; echo secret > "$S/default.json" ;;
          "auth logout") rm -f "$S/default.json" ;;
          "auth print-credentials --access-token") [ -f "$S/default.json" ] || { echo "not logged in"; exit 1; }
            echo x >> "$N"; echo "pretend-token-for-tests-$(wc -l < "$N" | tr -d ' ')" ;;
          *) exit 2 ;;
        esac

        """).write(to: u, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
        return u
    }
    func folder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-signin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func signsInReusesRefreshesAndSignsOut() async throws {
        setenv("ANTHROPIC_API_KEY", "someone-elses", 1)
        defer { unsetenv("ANTHROPIC_API_KEY") }
        let d = try folder(), home = d.appendingPathComponent("own")
        defer { try? FileManager.default.removeItem(at: d) }
        let s = ConsoleSignIn(folder: home, places: [try fakeTool(d)])
        #expect(await s.token() == nil)
        try await s.signIn()
        let first = await s.token()
        #expect(first == "pretend-token-for-tests-1")
        #expect(await s.token(fresh: true) == "pretend-token-for-tests-2")
        let mode = try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(await s.signOut())
        #expect(await s.token() == nil)
    }
    @Test func saysWhenTheToolIsMissingOrTheWrongOne() async throws {
        let d = try folder()
        defer { try? FileManager.default.removeItem(at: d) }
        let wrong = try fakeTool(d, apache: true)
        for places in [[], [wrong]] {
            let s = ConsoleSignIn(folder: d.appendingPathComponent("own"), places: places)
            await #expect(throws: ConsoleSignIn.Problem.toolMissing) { try await s.signIn() }
        }
    }
    @Test func sendsTheTokenAndRenewsItOnce() async throws {
        let server = LocalHTTP([[(Self.no, 0)], [(Client.head + Client.event(#"{"type":"message_stop"}"#), 0)]])
        let client = AnthropicClient(endpoint: server.url) { again in .token(again ? "new-token" : "old-token") }
        var seen = 0
        for try await _ in client.stream(ModelRequest(body: [:], betas: [])) { seen += 1 }
        let r = server.requests.map { $0.lowercased() }
        #expect(seen == 1 && r.count == 2)
        #expect(r[0].contains("authorization: bearer old-token\r\n") && r[1].contains("authorization: bearer new-token\r\n"))
        #expect(!r.contains { $0.contains("x-api-key") })
    }
    @Test func givesUpWhenTheSignInHasEnded() async {
        let server = LocalHTTP([[(Self.no, 0)], [(Self.no, 0)]])
        do {
            for try await _ in AnthropicClient(endpoint: server.url, credential: { _ in .token("same") }).stream(ModelRequest(body: [:], betas: [])) {}
            Issue.record("no error")
        } catch { #expect((error as? ModelError)?.friendly.contains("Connect again") == true) }
        #expect(server.requests.count == 1)
    }
}

@Suite struct Listening {
    func run(_ levels: [(Float, Double)]) -> [Double] {
        var e = Endpointer(), t = 0.0, ends: [Double] = []
        for (l, d) in levels { for _ in 0..<Int(d / 0.02) { t += 0.02; if e.hear(l, for: 0.02) { ends.append((t * 100).rounded() / 100) } } }
        return ends
    }
    @Test func endsAfterAPauseNotDuringOne() {
        let r = run([(0.001, 1), (0.08, 1.2), (0.001, 0.35), (0.07, 1), (0.001, 2), (0.05, 0.4), (0.001, 1)])
        #expect(r.count == 2 && abs(r[0] - 4.2) < 0.1)
    }
    @Test func ignoresClicksAndSteadyNoise() {
        #expect(run([(0.001, 1), (0.2, 0.06), (0.001, 3)]).isEmpty)
        // A fan: after a while it is background, and speech over it still ends.
        #expect(run([(0.010, 20), (0.09, 1), (0.010, 1)]).last.map { abs($0 - 21.6) < 0.2 } == true)
    }
    @Test func worksWithQuietMicrophones() { #expect(run([(0.0005, 1), (0.009, 1), (0.0005, 1)]).count == 1) }
}

@Suite struct TakingOver {
    @Test func noticesThePersonButNotAKnock() {
        let h = Hands()
        h.note(.mouseMoved, moved: 2)
        #expect(h.count == 0 && !h.isBusy)
        for _ in 0..<6 { h.note(.mouseMoved, moved: 4) }
        #expect(h.count > 0 && h.isBusy)
        h.forgive()
        #expect(!h.isBusy)
        h.note(.leftMouseDown)
        #expect(h.isBusy)
    }
    @Test func ignoresItsOwnInput() throws {
        let h = Hands()
        let e = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))
        e.setIntegerValueField(.eventSourceUserData, value: Pilot.tag)
        h.handle(.leftMouseDown, e)
        #expect(h.count == 0 && !h.isBusy)
    }
    @Test func knowsWhatMacOSLetThrough() {
        var session: [CGEventType: UInt32] = [.leftMouseDown: 100, .keyDown: 50, .mouseMoved: 900]
        var hardware: [CGEventType: UInt32] = [.leftMouseDown: 110, .keyDown: 70, .mouseMoved: 950]
        func count(_ appByApp: Bool) -> Delivery.Count {
            Delivery(read: { s, t in (s == .hidSystemState ? hardware : session)[t] ?? 0 }).count(appByApp: appByApp)
        }
        let before = count(true)
        // The person clicks and moves: both levels see it, and it is not ours.
        for t: CGEventType in [.leftMouseDown, .mouseMoved] { session[t]! += 1; hardware[t]! += 1 }
        #expect(count(true) == before)
        // Ours skips the hardware level.
        session[.leftMouseDown]! += 1
        #expect(count(true) == .init(moves: before.moves, presses: before.presses + 1))
        session[.mouseMoved]! += 3
        #expect(count(true) == .init(moves: before.moves + 3, presses: before.presses + 1))
        // With access to every app, ours goes in at the hardware level and shows at both.
        let all = count(false)
        for k: CGEventType in [.keyDown] { session[k]! += 1; hardware[k]! += 1 }
        #expect(count(false) == .init(moves: all.moves, presses: all.presses + 1))
    }
    @Test func waitsUntilTheyLetGo() async {
        let h = Hands()
        h.note(.keyDown, key: 0)
        let t = ContinuousClock.now
        await h.waitUntilQuiet()
        #expect((ContinuousClock.now - t).seconds > 0.8)
    }
    @Test func escapeTwiceStops() {
        let h = Hands(), hits = Counter()
        h.onDoubleEscape = { hits.add() }
        h.note(.keyDown, key: 53)
        #expect(hits.n == 0)
        h.note(.keyDown, key: 53, isRepeat: true)
        #expect(hits.n == 0)
        h.note(.keyDown, key: 53)
        #expect(hits.n == 1)
        h.note(.keyDown, key: 53)
        #expect(hits.n == 1)
    }
}
final class Counter: @unchecked Sendable { private let l = NSLock(); private var v = 0; var n: Int { l.withLock { v } }; func add() { l.withLock { v += 1 } } }

@Suite struct WhoseWindow {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982), free = CGRect(x: 0, y: 33, width: 1512, height: 892)
    func owner(_ x: Double, _ y: Double) -> pid_t? {
        typealias W = AX.Window
        // Front to back, as macOS lists them, with another app's see-through layer over everything.
        let w = [W(pid: 9, owner: "Window Server", layer: 2_147_483_630, frame: CGRect(x: 500, y: 600, width: 28, height: 40)),
                 W(pid: 5, owner: "Other", layer: 104, frame: CGRect(x: 502, y: 5, width: 509, height: 116)),
                 W(pid: 5, owner: "Other", layer: 102, frame: screen),
                 W(pid: 9, owner: "Window Server", layer: 24, frame: CGRect(x: 0, y: 0, width: 1512, height: 33)),
                 W(pid: 4, owner: "Dock", layer: 20, frame: screen), W(pid: 1, owner: "Us", layer: 3, frame: CGRect(x: 496, y: 35, width: 520, height: 300)),
                 W(pid: 2, owner: "Front", layer: 0, frame: CGRect(x: 100, y: 100, width: 800, height: 600)),
                 W(pid: 3, owner: "Back", layer: 0, frame: screen)]
        return AX.owner(at: CGPoint(x: x, y: y), windows: w, displays: [screen], free: [free], me: 1, front: 2)
    }
    @Test func findsTheAppUnderThePointer() {
        #expect(owner(510, 610) == 2 && owner(600, 200) == 2 && owner(1300, 500) == 3)
        #expect(owner(600, 60) == 5, "another app's bar")
        #expect(owner(40, 10) == 2, "the menu bar")
        #expect(owner(700, 960) == 4, "the Dock")
    }
}

@Suite struct Opening {
    @Test func sortsAddressesFilesAndApps() {
        #expect(Opener.plan("https://example.com/a?b=c") == .web(URL(string: "https://example.com/a?b=c")!))
        #expect(Opener.plan("example.com/a") == .web(URL(string: "https://example.com/a")!))
        #expect(Opener.plan("Notes") == .app("Notes") && Opener.plan("Visual Studio Code.app") == .app("Visual Studio Code"))
        #expect(Opener.plan("/tmp/../etc/hosts") == .file(URL(fileURLWithPath: "/etc/hosts")))
        for bad in ["javascript:alert(1)", "shortcuts://run-shortcut?name=x", "tel:911", "ssh://host"] {
            if case .refuse = Opener.plan(bad) {} else { Issue.record("\(bad) was not refused") }
        }
    }
    @Test func findsAppsAndSpotsPrograms() throws {
        #expect(Opener.findApp("textedit")?.lastPathComponent == "TextEdit.app")
        #expect(Opener.findApp("Terminal") != nil && Opener.findApp("No Such App 123") == nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("go"), note = dir.appendingPathComponent("note.txt")
        try "#!/bin/sh".write(to: script, atomically: true, encoding: .utf8)
        try "hi".write(to: note, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        #expect(Opener.runsCode(script) && Opener.runsCode(URL(fileURLWithPath: "/x/a.command")) && !Opener.runsCode(note) && !Opener.runsCode(dir))
    }
    @Test @MainActor func mapsKeysOnThisKeyboard() {
        for c in "abcxyz0129/-=" { #expect(Pilot.keyCode(for: c) != nil, "\(c)") }
        #expect(Pilot.keyCode(for: "?")?.shift == true && Pilot.keyCode(for: "a")?.shift == false && Pilot.keyCode(for: "漢") == nil)
    }
}

/// The relay program, the private socket and the protocol together, as Claude Code would use them.
@Suite struct Bridge {
    final class StillMac: Cockpit, @unchecked Sendable {
        let released = Counter()
        func snapshot(settled: Bool) async throws -> Snapshot { Snapshot(jpeg: Data(repeating: 7, count: 300_000), mapper: DisplayMapper(image: Size(100, 100), display: Rect(0, 0, 100, 100))) }
        func zoom(_ r: Rect, on s: Snapshot) async throws -> Data { Data() }
        func target(of a: ComputerAction, on s: Snapshot) async -> TargetInfo { TargetInfo() }
        func perform(_ a: ComputerAction, on s: Snapshot) async throws -> String { if case .wait(let t) = a { try await Task.sleep(for: .seconds(t)) }; return "OK" }
        func type(_ t: String) async throws {}
        func releaseEverything() async { released.add() }
        func draw(_ d: Drawing, on s: Snapshot) async {}
        func open(_ w: String) async throws -> String { "OK" }
        func outline(on s: Snapshot) async -> String { "" }
        func switchDisplay(to i: Int) async throws {}
        func approve(_ r: ApprovalRequest) async -> Bool { true }
        func handsOnCount() async -> Int { 0 }
        func waitForHandsOff() async {}
    }

    @Test func passesWholeConversations() async throws {
        let mac = StillMac()
        let path = "/tmp/skydive-test-\(getpid()).sock"
        let server = LocalServer { MCPSession(cockpit: mac, policy: { SafetyPolicy() }, hooks: .init(authorize: { _ in true }, status: { _ in })) }
        try server.start(path: path)
        defer { server.stop(path: path) }
        var info = stat()
        #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)

        let relay = Bundle(for: Counter.self).bundleURL.deletingLastPathComponent().appendingPathComponent("skydive-mcp")
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = relay
        p.environment = ["SKYDIVE_SOCKET": path]
        p.standardInput = input; p.standardOutput = output
        try p.run()
        for line in [#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"test"}}}"#,
                     #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                     #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"look","arguments":{}}}"#,
                     #"{"jsonrpc":"2.0","id":"three","method":"tools/call","params":{"name":"act","arguments":{"steps":[{"action":"wait","duration":0.1},{"action":"left_click","coordinate":[5,5]}]}}}"#] {
            input.fileHandleForWriting.write(Data((line + "\n").utf8))
        }
        // Read until all three replies are in, then hang up.
        var data = Data()
        while data.filter({ $0 == 0x0A }).count < 3 {
            let d = output.fileHandleForReading.availableData
            if d.isEmpty { break }
            data.append(d)
        }
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        let replies = try data.split(separator: 0x0A).map { try JSONValue.parse(Data($0)) }
        #expect(replies.map { $0["id"] } == [1, 2, "three"] && p.terminationStatus == 0)
        #expect(replies[1]["result"]?["content"]?.array?.last?["data"]?.string?.count == 400_000)
        #expect(replies[2]["result"]?["isError"] == nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(mac.released.n > 0)  // hanging up lets go of everything
    }
}

@Suite struct Settling {
    let start = ContinuousClock.now
    func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
    func motion() -> Motion { var m = Motion(); m.reset(width: 320, height: 64); return m }

    @Test func findsTheChangedParts() {
        // 70 x 40 pixels: three columns and two rows, the last ones cut off. Rows padded to 300 bytes.
        var a = [UInt8](repeating: 7, count: 300 * 40), b = a
        func diff() -> [Int] { a.withUnsafeBytes { p in b.withUnsafeBytes { Motion.difference(p.baseAddress!, 300, $0.baseAddress!, 300, width: 70, height: 40) } } }
        #expect(diff().isEmpty)
        b[5 * 300 + 290] = 1  // padding is not part of the picture
        #expect(diff().isEmpty)
        b[5 * 300 + 33 * 4] = 1
        b[39 * 300 + 69 * 4] = 1
        #expect(diff() == [1, 5])
        a = b
        #expect(diff().isEmpty)
    }
    @Test func waitsForAReactionButNotForASpinner() {
        var m = motion()
        for ms in stride(from: 0, to: 2000, by: 33) { m.note([3], at: at(ms)) }  // a spinner, all along
        #expect(m.lastReaction(since: at(1000)) == nil)
        #expect(m.lastReaction(since: nil) != nil)  // without an action there is nothing to compare with
        m.note([12], at: at(1100))
        #expect(m.lastReaction(since: at(1000)) == at(1100))
        #expect(m.area(since: at(1000), after: at(1050)) == CGRect(x: 64, y: 32, width: 32, height: 32))
    }
    @Test func aScrollStartedByTheActionCounts() {
        var m = motion()
        m.note([5], at: at(0))  // changed earlier, then rested
        for ms in stride(from: 1010, to: 3000, by: 33) { m.note([5], at: at(ms)) }
        #expect(m.lastReaction(since: at(1000)).map { $0 > at(2900) } == true)
    }
}
