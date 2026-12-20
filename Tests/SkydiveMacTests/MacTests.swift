import AppKit
import Carbon.HIToolbox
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
                    if text.hasPrefix("GET"), text.hasSuffix("\r\n\r\n") { break }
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
    @Test func tellsALostConversationFromOtherErrors() async {
        let body = #"{"type":"error","error":{"type":"not_found_error","message":"Gone","details":{"error_code":"thread_not_found"}}}"#
        let server = LocalHTTP([[("HTTP/1.1 404 Not Found\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n" + body, 0)]])
        do {
            for try await _ in AnthropicClient(endpoint: server.url, credential: { _ in .key("k") }).stream(ModelRequest(body: [:], betas: [])) {}
            Issue.record("no error")
        } catch { #expect(error as? ModelError == .thread("thread_not_found", "Gone")) }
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
    @Test(arguments: FakeWatch.End.allCases) func theEndOfWatchingCounts(_ end: FakeWatch.End) {
        let w = FakeWatch(), h = w.hands
        #expect(h.start() && h.start() && h.isWatching && w.opened == 1)
        let before = (h.count, h.lapses)
        w.end(end)
        #expect(h.count == before.0 + 1 && h.lapses == before.1 + 1 && !h.isWatching && w.closed == 1)
        h.stop()
        #expect(h.count == before.0 + 1 && w.closed == 1)
        (w.allowed, w.on) = (true, true)
        #expect(h.start() && w.opened == 2 && h.count == before.0 + 1)
    }
    @Test func aPauseInTheWatchCounts() throws {
        let w = FakeWatch(), h = w.hands, e = try #require(CGEvent(source: nil))
        h.start()
        for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let before = (h.count, h.lapses)
            w.on = false
            h.handle(type, e)
            #expect(h.isWatching && h.count == before.0 + 1 && h.lapses == before.1 + 1)  // on again, but something may have been missed
        }
    }
    @Test func doesNotWatchWithoutPermission() {
        let w = FakeWatch()
        w.allowed = false
        #expect(!w.hands.start() && w.opened == 0)  // macOS could agree and leave out the keyboard
        (w.allowed, w.opens) = (true, false)
        #expect(!w.hands.start() && !w.hands.isWatching)
        (w.opens, w.startsOn) = (true, false)
        #expect(!w.hands.start() && w.closed == 1)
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

/// macOS's side of the take-over watch, without a real event tap or permission.
final class FakeWatch: @unchecked Sendable {
    enum End: CaseIterable, Sendable { case stopped, switchedOff, permissionGone }
    var allowed = true, opens = true, startsOn = true, on = false, opened = 0, closed = 0
    private var made: Hands!
    var hands: Hands { made }
    init() {
        made = Hands(isAllowed: { [unowned self] in allowed }, open: { [unowned self] _ in
            guard opens else { return nil }
            (opened, on) = (opened + 1, startsOn)
            return Hands.Tap(isOn: { self.on }, turnOn: { self.on = true }, close: { self.closed += 1; self.on = false })
        })
    }
    func end(_ how: End) {
        switch how { case .stopped: hands.stop(); case .switchedOff: on = false; case .permissionGone: allowed = false }
    }
}

/// The real hands, pilot and engine. Only macOS is missing: nothing is tapped, asked for or sent.
@Suite(.serialized) struct FailsClosed {
    private static let up: Set<CGEventType> = [.keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp]
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [CGEventType] = [], asked = 0, lostAt: Int?
        var types: [CGEventType] { lock.withLock { all } }
        /// What macOS got after the first no.
        var afterLoss: [CGEventType] { lock.withLock { lostAt.map { Array(all[$0...]) } ?? [] } }
        /// Says yes this many times.
        func allows(_ n: Int) -> Bool { lock.withLock { asked += 1; if asked > n, lostAt == nil { lostAt = all.count }; return asked <= n } }
        func add(_ e: CGEvent) -> Int { lock.withLock { all.append(e.type); return all.count } }
        /// A press that was never let go, or a release of something that was not pressed.
        var isBalanced: Bool {
            types.reduce(into: (held: 0, ok: true)) { r, t in
                if [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(t) { r.held += 1 }
                if FailsClosed.up.contains(t) { r.held -= 1; r.ok = r.ok && r.held >= 0 }
            } == (0, true)
        }
    }
    enum Route: CaseIterable, Sendable { case move, click, triple, button, drag, scroll, type, returns, press, hold }
    private func send(_ route: Route, with p: Pilot) async throws {
        let far = CGPoint(x: 60, y: 0), x = KeyChord(key: .code(7, name: "x"))
        switch route {
        case .move: try await p.move(to: far)
        case .click: try await p.click(.right, count: 1, at: .zero, modifiers: [])
        case .triple: try await p.click(.left, count: 3, at: .zero, modifiers: [])
        case .button: try await p.button(down: true); try await p.button(down: false)
        case .drag: try await p.drag(from: .zero, to: far, modifiers: [])
        case .scroll: try await p.scroll(.down, amount: 4, at: nil, modifiers: [])
        case .type: try await p.type("abcdef")
        case .returns: try await p.type("a\n\n\n")
        case .press: try await p.press(x, times: 5)
        case .hold: try await p.hold(x, seconds: 0.3)
        }
    }

    @Test(arguments: Route.allCases) func aStepStopsWhereverTheWatchEnds(_ route: Route) async throws {
        let whole = Sent()
        try await send(route, with: Pilot(pointer: { .zero }, post: { e, _ in _ = whole.add(e) }))
        let presses = whole.types.filter { !Self.up.contains($0) }.count
        #expect(presses > 0)
        for n in 0..<min(presses, 12) {
            let sent = Sent()
            let p = Pilot(pointer: { .zero }, mayGoOn: { sent.allows(n) }, post: { e, _ in _ = sent.add(e) })
            await #expect(throws: ActionError.self) { try await send(route, with: p) }
            await p.releaseEverything()  // as the runner does after any failure
            let names = sent.types.map(\.rawValue)
            #expect(sent.afterLoss.allSatisfy(Self.up.contains), "\(route) after \(n): \(names)")  // nothing new
            #expect(sent.afterLoss.count <= 1 && sent.isBalanced, "\(route) after \(n): \(names)")  // let go of what was pressed, and only that
            print("PILOT \(route) lost after \(n): \(names), after the loss: \(sent.afterLoss.map(\.rawValue))")
        }
    }

    @Test func aReleaseNobodyNeedsIsNotSent() async {
        for watched in [false, true] {
            let sent = Sent(), p = Pilot(pointer: { .zero }, mayGoOn: { watched }, post: { e, _ in _ = sent.add(e) })
            await #expect(throws: ActionError.self) { try await p.button(down: false) }  // the person may be holding it
            await p.releaseEverything()
            #expect(sent.types.isEmpty && !Pilot.notYet())
            guard watched else { continue }
            try? await p.button(down: true)
            await p.releaseEverything()  // and what was let go once is not let go again
            await #expect(throws: ActionError.self) { try await p.button(down: false) }
            await p.releaseEverything()
            #expect(sent.types == [.leftMouseDown, .leftMouseUp])
        }
    }

    /// The word that the watch lapsed can come late, when whoever is next already holds something.
    @Test func aLateReleaseLeavesTheNextPressAlone() async throws {
        let sent = Sent(), p = Pilot(pointer: { .zero }, post: { e, _ in _ = sent.add(e) })
        await p.set(appByApp: true, lapses: 0, mayGoOn: { true })
        try await p.button(down: true)
        await p.set(appByApp: true, lapses: 1, mayGoOn: { true })  // the next step, after a lapse
        #expect(sent.types == [.leftMouseDown, .leftMouseUp])
        try await p.button(down: true)
        await p.release(before: 1)
        #expect(sent.types == [.leftMouseDown, .leftMouseUp, .leftMouseDown])
        await p.release(before: 2)
        #expect(sent.types == [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
    }

    /// Every lapse takes away what was seen before it, also one that is over again.
    @MainActor @Test(arguments: Off.allCases) func aLapseChangesTheMarkOnPictures(_ how: Off) async throws {
        let w = FakeWatch()
        let engine = Engine(overlay: Overlay(), hands: w.hands, pilot: Pilot(pointer: { .zero }, post: { _, _ in }), isTrusted: { true }, askToListen: {})
        #expect(await engine.watchMark() == nil)
        await engine.startWatching()
        let mark = try #require(await engine.watchMark())
        #expect(await engine.watchMark() == mark)
        switch how {
        case .stopped: w.end(.stopped)
        case .switchedOff: w.end(.switchedOff)
        case .permissionGone: w.end(.permissionGone)
        case .paused: w.hands.handle(.tapDisabledByTimeout, try #require(CGEvent(source: nil)))
        }
        #expect(await (engine.watchMark() != nil) == (how == .paused))
        w.allowed = true
        await engine.startWatching()
        #expect(await engine.watchMark() == mark + 1)
    }

    @Test(arguments: [Route.click, .press, .button, .drag, .hold]) func cancellingStillLetsGo(_ route: Route) async {
        let sent = Sent(), p = Pilot(pointer: { .zero }, post: { e, _ in if sent.add(e) == 1 { withUnsafeCurrentTask { $0?.cancel() } } })
        await Task { try? await send(route, with: p) }.value
        await p.releaseEverything()
        #expect(sent.isBalanced && sent.types.count == 2, "\(route): \(sent.types.map(\.rawValue))")
    }

    @Test func aHeldKeyIsLetGoSoonAfterTheWatchEnds() async {
        let sent = Sent(), start = ContinuousClock.now
        let p = Pilot(pointer: { .zero }, mayGoOn: { sent.allows(3) }, post: { e, _ in _ = sent.add(e) })
        await #expect(throws: ActionError.self) { try await p.hold(KeyChord(key: .code(7, name: "x")), seconds: 5) }
        #expect(sent.types == [.keyDown, .keyUp] && ContinuousClock.now - start < .seconds(2))
    }

    enum Loss: CaseIterable, Sendable { case switchedOff, permissionGone, paused, untrusted, restarted }
    @MainActor @Test(arguments: Loss.allCases) func theEngineStopsMidWord(_ loss: Loss) async throws {
        let w = FakeWatch(), sent = Sent(), trusted = Switch()
        let pilot = Pilot(pointer: { .zero }, mayGoOn: { false }, post: { e, _ in
            guard sent.add(e) == 3 else { return }  // the second letter goes down
            switch loss {
            case .switchedOff: w.end(.switchedOff)
            case .permissionGone: w.end(.permissionGone)
            case .paused: w.hands.handle(.tapDisabledByTimeout, e)
            case .untrusted: trusted.set(false)
            case .restarted: w.end(.switchedOff); _ = w.hands.start()
            }
        })
        let engine = Engine(overlay: Overlay(), hands: w.hands, pilot: pilot, isTrusted: { trusted.isOn }, askToListen: { Issue.record("Asked for a permission") })
        await engine.startWatching()
        guard !IsSecureEventInputEnabled() else { return }  // a password field has focus on this Mac right now
        await #expect { try await engine.type("abcdef") } throws: { if case .interrupted = $0 as? ActionError { true } else { false } }
        #expect(sent.types == [.keyDown, .keyUp, .keyDown, .keyUp])
    }

    @MainActor @Test func theEngineSendsNothingWithoutAWatch() async {
        for (trusts, allowed, opens) in [(false, true, true), (true, false, true), (true, true, false)] {
            let w = FakeWatch(), sent = Sent(), asked = Counter()
            (w.allowed, w.opens) = (allowed, opens)
            let pilot = Pilot(pointer: { .zero }, mayGoOn: { false }, post: { e, _ in _ = sent.add(e) })
            let engine = Engine(overlay: Overlay(), hands: w.hands, pilot: pilot, isTrusted: { trusts }, askToListen: { asked.add() })
            await engine.startWatching()
            #expect(asked.n == 0)
            let s = Snapshot(jpeg: Data(), mapper: DisplayMapper(image: Size(100, 100), display: Rect(0, 0, 100, 100)))
            await #expect(throws: ActionError.self) { try await engine.type("a") }
            await #expect(throws: ActionError.self) { try await engine.aim(at: Point(1, 1), on: s) }
            await #expect(throws: ActionError.self) { try await engine.perform(.key(KeyChord(key: .code(7, name: "x")), times: 1), on: s) }
            await #expect(throws: ActionError.self) { _ = try await engine.open("No such app, and it must not even look") }
            #expect(sent.types.isEmpty && asked.n == (trusts ? 4 : 0))
        }
    }

    enum Off: CaseIterable, Sendable { case stopped, switchedOff, permissionGone, paused }
    @MainActor @Test(arguments: Off.allCases) func nothingStaysPressedOnceTheWatchIsOff(_ how: Off) async throws {
        let w = FakeWatch(), sent = Sent(), pilot = Pilot(pointer: { .zero }, post: { e, _ in _ = sent.add(e) })
        let engine = Engine(overlay: Overlay(), hands: w.hands, pilot: pilot, isTrusted: { true }, askToListen: {})
        await engine.startWatching()
        try await pilot.button(down: true)
        switch how {
        case .stopped: w.end(.stopped)
        case .switchedOff: w.end(.switchedOff)
        case .permissionGone: w.end(.permissionGone)
        case .paused: w.hands.handle(.tapDisabledByTimeout, try #require(CGEvent(source: nil)))
        }
        #expect(w.hands.isWatching == (how == .paused))  // asking is how the app finds out
        for _ in 0..<200 where sent.types.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(sent.types == [.leftMouseDown, .leftMouseUp])
    }
}
final class Switch: @unchecked Sendable { private let l = NSLock(); private var v = true; var isOn: Bool { l.withLock { v } }; func set(_ x: Bool) { l.withLock { v = x } } }

final class Counter: @unchecked Sendable { private let l = NSLock(); private var v = 0; var n: Int { l.withLock { v } }; func add() { l.withLock { v += 1 } } }

func built(_ name: String) -> URL { Bundle(for: Counter.self).bundleURL.deletingLastPathComponent().appendingPathComponent(name) }

/// Real windows of separate programs, shown for a moment near the left edge of the screen.
@Suite(.serialized) struct WhoGetsTheClick {
    private final class Cover {
        let process = Process(), input = Pipe(), output = Pipe()
        var pid: pid_t { process.processIdentifier }
        init(_ kind: String) throws {
            process.executableURL = built("SkydivePlayground")
            process.arguments = ["--cover", kind, "30", "640", "60", "60"]
            process.standardInput = input; process.standardOutput = output
            try process.run()
            _ = output.fileHandleForReading.availableData  // "ready"
        }
        deinit { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
    }
    private let p = CGPoint(x: 60, y: 670)
    /// AppKit answers 0 for every point until the app object exists, which it may not when these run on their own.
    @MainActor init() { _ = NSApplication.shared }
    @MainActor private func settles(on pid: pid_t) async -> Bool {
        for _ in 0..<40 {
            if AX.owner(at: p) == pid { try? await Task.sleep(for: .milliseconds(100)); return AX.owner(at: p) == pid }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    @MainActor @Test func passesOverWindowsThatLetClicksThrough() async throws {
        let base = try Cover("base")
        #expect(await settles(on: base.pid))
        let drawing = try Cover("through")
        try await Task.sleep(for: .milliseconds(300))
        let above = AX.Window.all().filter { $0.frame.contains(p) }.map(\.pid)
        #expect(above.firstIndex(of: drawing.pid)! < above.firstIndex(of: base.pid)!)  // it really is on top
        #expect(AX.owner(at: p) == base.pid)
    }
    @MainActor @Test(arguments: ["solid", "glass"]) func countsEveryOverlayThatTakesClicks(_ kind: String) async throws {
        let base = try Cover("base")
        #expect(await settles(on: base.pid))
        let overlay = try Cover(kind)
        #expect(await settles(on: overlay.pid))
    }
    @MainActor @Test func noticesAnOverlayThatComesInFront() async throws {
        let base = try Cover("base")
        #expect(await settles(on: base.pid))
        let before = AX.owner(at: p)
        var overlay: Cover? = try Cover("solid")
        #expect(await settles(on: overlay!.pid) && AX.owner(at: p) != before)
        overlay = nil
        #expect(await settles(on: base.pid))
    }
}

@Suite struct WhoIsConnected {
    private func run(_ path: String, _ args: [String], _ socket: String) throws -> (Process, Pipe) {
        let p = Process(), input = Pipe()
        p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        p.environment = ["SKYDIVE_SOCKET": socket]; p.standardInput = input; p.standardOutput = Pipe()
        try p.run()
        return (p, input)
    }
    @Test func aReconnectIsTheSameAndAnotherProgramIsNot() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-peer-\(getpid()).sock").path, lock = NSLock()
        nonisolated(unsafe) var ids: [String] = []
        let server = LocalServer { id in
            lock.withLock { ids.append(id) }
            return MCPSession(id: id, cockpit: Bridge.StillMac(), policy: { SafetyPolicy() }, hooks: .init(authorize: { _ in .allowed }, status: { _ in }))
        }
        try server.start(path: path)
        defer { server.stop(path: path) }
        func next(_ program: String, _ args: [String] = []) async throws -> String {
            let n = lock.withLock { ids.count }, (p, input) = try run(program, args, path)
            for _ in 0..<60 where lock.withLock({ ids.count }) == n { try await Task.sleep(for: .milliseconds(50)) }
            try input.fileHandleForWriting.close()
            p.waitUntilExit()
            return try #require(lock.withLock { ids.count > n ? ids.last : nil })
        }
        let relay = built("skydive-mcp").path
        let first = try await next(relay), again = try await next(relay)
        #expect(first == again && first == Peer.Process(getpid())?.id)  // two relays, both started by this test
        let other = try await next("/bin/sh", ["-c", "\"$0\"; true", relay])  // the same relay, started by another program
        #expect(other != first)
        #expect(Peer.isRunning(first) && !Peer.isRunning(other) && !Peer.isRunning("\(getpid())@0.0"))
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
        let keys = Pilot.keys()
        for c in "abcxyz0129/-=" { #expect(keys[c] != nil, "\(c)") }
        #expect(keys["?"]?.shift == true && keys["a"]?.shift == false && keys["漢"] == nil)
    }
}

/// The relay program, the private socket and the protocol together, as Claude Code would use them.
@Suite struct Bridge {
    final class StillMac: Cockpit, @unchecked Sendable {
        let released = Counter()
        var dragLookup: ((CGPoint) -> TargetInfo)?
        var aimed = false, dragged = false
        func snapshot(settled: Bool) async throws -> Snapshot { Snapshot(jpeg: Data(repeating: 7, count: 300_000), mapper: DisplayMapper(image: Size(100, 100), display: Rect(0, 0, 100, 100)), watch: 0) }
        func watchMark() async -> Int? { 0 }
        func zoom(_ r: Rect, on s: Snapshot) async throws -> Data { Data() }
        func target(of a: ComputerAction, on s: Snapshot) async -> TargetInfo {
            if case .drag(let from, let to, _) = a, let dragLookup {
                return await Engine.dragTarget(from: CGPoint(x: from.x, y: from.y), to: CGPoint(x: to.x, y: to.y),
                                               blocked: SafetyPolicy.defaultBlockedApps, lookup: dragLookup)
            }
            return TargetInfo()
        }
        func aim(at p: Point, on snapshot: Snapshot) async throws { aimed = true }
        func perform(_ a: ComputerAction, on s: Snapshot) async throws -> String {
            if case .drag = a { dragged = true }
            if case .wait(let t) = a { try await Task.sleep(for: .seconds(t)) }
            return "OK"
        }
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
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-test-\(getpid()).sock").path
        let server = LocalServer { MCPSession(id: $0, cockpit: mac, policy: { SafetyPolicy() }, hooks: .init(authorize: { _ in .allowed }, status: { _ in })) }
        try server.start(path: path)
        defer { server.stop(path: path) }
        var info = stat()
        #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)

        let relay = built("skydive-mcp")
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
        #expect(m.isSettled(since: at(1000), waited: .zero, at: at(2000)))
        #expect(!m.isSettled(since: nil, waited: .zero, at: at(2000)))  // without an action there is nothing to compare with
        m.note([12], at: at(1100))
        #expect(!m.isSettled(since: at(1000), waited: .zero, at: at(1200)) && m.isSettled(since: at(1000), waited: .zero, at: at(1220)))
        #expect(m.area(since: at(1000), after: at(1050)) == CGRect(x: 64, y: 32, width: 32, height: 32))
    }
    /// 40 x 30 parts, like a real picture. 60 of them are a twentieth.
    func screen() -> Motion { var m = Motion(); m.reset(width: 1280, height: 960); return m }
    @Test func somethingSmallThatNeverRestsIsNotWaitedForLong() {
        var m = screen()
        for ms in stride(from: 0, to: 1000, by: 33) { m.note(Array(100..<132), at: at(ms)) }  // a new spinner, started by the action
        #expect(!m.isSettled(since: start, waited: .milliseconds(200), at: at(990)))
        #expect(m.isSettled(since: start, waited: .milliseconds(300), at: at(990)))
        // A page that is still loading is.
        m.note(Array(200..<400), at: at(980))
        #expect(!m.isSettled(since: start, waited: .milliseconds(800), at: at(990)))
        #expect(m.isSettled(since: start, waited: .milliseconds(80), at: at(1200)))
    }
    @Test func aWaitIsOverOnceMuchHasChangedAndRested() {
        var m = screen()
        #expect(!m.hasArrived(since: start, at: at(1500)))  // nothing has happened yet
        m.note(Array(0..<30), at: at(100))
        #expect(!m.hasArrived(since: start, at: at(1500)))  // a button that lit up is not the page
        m.note(Array(0..<500), at: at(800))
        #expect(!m.hasArrived(since: start, at: at(1200)))
        for ms in stride(from: 800, to: 1600, by: 33) { m.note([700, 701], at: at(ms)) }  // and an advert that blinks
        #expect(m.hasArrived(since: start, at: at(1600)))
        #expect(!m.hasArrived(since: at(900), at: at(1600)))  // it came before the wait began
    }
    @Test func aScrollStartedByTheActionCounts() {
        var m = motion()
        m.note([5], at: at(0))  // changed earlier, then rested
        for ms in stride(from: 1010, to: 3000, by: 33) { m.note([5], at: at(ms)) }
        #expect(!m.isSettled(since: at(1000), waited: .zero, at: at(3000)))
    }
}

@Suite struct TargetingTests {
    @Test func aLeftoverDraftDoesNotBlockTypingOrMoving() {
        #expect(PanelAction.decide(isKey: false, hasDraft: true, question: false, access: false,
                                   busy: false, mouseDown: false) == .proceed)
    }

    @Test func panelProtectsActiveEditingAndUnsafeMoves() {
        for key in [true, false] {
            func decide(draft: Bool = false, question: Bool = false, access: Bool = false, busy: Bool = false,
                        mouse: Bool = false, hit: Bool = true, room: Bool = true) -> PanelAction {
                PanelAction.decide(isKey: key, hasDraft: draft, question: question, access: access,
                                   busy: busy, mouseDown: mouse, ownsPoint: hit, hasRoom: room)
            }
            #expect(decide() == (key ? .yieldKeyboard : .proceed))
            if key { #expect(decide(draft: true) == .writing) }
            #expect(decide(question: true) == .question)
            #expect(decide(access: true) == .question)
            #expect(decide(busy: true) == .busy)
            #expect(decide(mouse: true) == .busy)
            #expect(decide(hit: false) == .stop)
            #expect(decide(room: false) == .stop)
            if !key {
                #expect(decide(draft: true, question: true) == .question)
                #expect(decide(draft: true, mouse: true) == .busy)
                #expect(decide(draft: true, hit: false) == .stop)
                #expect(decide(draft: true, room: false) == .stop)
            }
        }
    }

    @Test func panelChecksBeforeLookupAndAgainAtDispatch() throws {
        let notes = TargetInfo(appName: "Notes", bundleID: "com.apple.Notes", processID: 42)
        let idle = PanelAction.decide(isKey: false, hasDraft: true, question: false, access: false, busy: false, mouseDown: false)
        #expect(Engine.keyboardTarget(idle) { notes } == notes)
        try Engine.checkKeyboard(idle)
        for (action, reason) in [(PanelAction.writing, "writing"), (.question, "question"), (.busy, "mouse or keyboard"),
                                 (.yieldKeyboard, "keyboard"), (.stop, "keyboard")] {
            let t = Engine.keyboardTarget(action) { Issue.record("Looked past the panel"); return notes }
            let why = try #require(t.panelRefusal)
            #expect(why.contains(reason))
            #expect(SafetyPolicy().review(.type("a"), target: t) == .block(why))
            #expect(SafetyPolicy(blockedApps: []).review(.type("a"), target: t) == .block(why))
            #expect(throws: action == .busy ? ActionError.interrupted(BatchRunner.personTookOver) : ActionError.blocked(why)) {
                try Engine.checkKeyboard(action)
            }
        }
    }

    @MainActor @Test func dispatchChecksTheCurrentPanel() async throws {
        let engine = Engine(overlay: Overlay())
        engine.panelAction = { point in
            #expect(point == nil)
            return .proceed
        }
        try await engine.checkKeyboard()
        engine.panelAction = { _ in .busy }
        await #expect(throws: ActionError.interrupted(BatchRunner.personTookOver)) { try await engine.checkKeyboard() }
        engine.panelAction = { _ in .yieldKeyboard }
        await #expect(throws: ActionError.self) { try await engine.checkKeyboard() }
    }

    @Test func dragChecksThePointerBeforePosting() async {
        let pilot = Pilot(pointer: { CGPoint(x: 12, y: 20) }, post: { _, _ in
            Issue.record("Tried to post from an unverified drag start")
            throw ActionError.failed("Fake event sink")
        })
        await #expect(throws: ActionError.failed("The pointer moved away from the start of the drag. Nothing was dragged.")) {
            try await pilot.drag(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 30, y: 40), modifiers: [])
        }
    }

    @Test func dragMustStartAtTheCheckedPoint() throws {
        let start = CGPoint(x: 10, y: 20)
        try Pilot.checkDragStart(start, pointer: start)
        try Pilot.checkDragStart(start, pointer: CGPoint(x: 9, y: 20))
        for p in [CGPoint(x: 10, y: 21.01), CGPoint(x: 9, y: 19)] {
            #expect(throws: ActionError.self) { try Pilot.checkDragStart(start, pointer: p) }
        }
    }

    @Test func rechecksBothDragEndpointsBeforePressing() async throws {
        let start = TargetInfo(bundleID: "com.example.source", processID: 4)
        let drop = TargetInfo(bundleID: "com.example.drop", processID: 5)
        for kind in ["unchanged", "start process", "drop process", "drop app", "drop lost"] {
            let mac = Bridge.StillMac()
            mac.dragLookup = { [unowned mac] p in
                var t = p.x == 1 ? start : drop
                if mac.aimed {
                    switch (kind, p.x) {
                    case ("start process", 1), ("drop process", 9): t.processID = 8
                    case ("drop app", 9): t = TargetInfo(bundleID: "com.example.other", processID: 9)
                    case ("drop lost", 9): t = TargetInfo()
                    default: break
                    }
                }
                return t
            }
            let runner = BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: try await mac.snapshot(settled: false))
            let call = ToolCall(id: "1", name: "left_click_drag", toolset: "computer", input: ["start_coordinate": [1,1], "coordinate": [9,9]])
            let result = await runner.run(AsyncStream { $0.yield(.call(call)); $0.finish() })
            #expect(mac.aimed && mac.dragged == (kind == "unchanged") && result[0].isError == !mac.dragged, "\(kind)")
        }
    }
    @Test func zoomsOnTheDisplayInThePicture() throws {
        let all = [DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)), DisplayInfo(id: 2, bounds: CGRect(x: 1440, y: 0, width: 1920, height: 1080))]
        func picture(_ r: Rect) -> DisplayMapper { DisplayMapper(image: Size(1366, 768), display: r) }
        #expect(try Engine.display(of: picture(Rect(1440, 0, 1920, 1080)), in: all).id == 2)
        #expect(throws: ActionError.self) { try Engine.display(of: picture(Rect(1440, 0, 1280, 720)), in: all) }  // unplugged or rearranged since
    }
    @Test func ownWindowAlwaysBlocksEvenWithAnUncertainHit() {
        for hit in [AX.target(at: .zero, isOwnPanel: true, owner: nil),
                    AX.target(at: .zero, isOwnPanel: false, owner: ProcessInfo.processInfo.processIdentifier)] {
            #expect(SafetyPolicy().isBlocked(bundleID: hit.bundleID))
            #expect(SafetyPolicy().review(.mouseDown, target: hit) == .block(SafetyPolicy.ownWindow))
        }
        let first = TargetInfo(bundleID: "com.spotify.client", processID: 123)
        #expect(!first.sameApp(as: TargetInfo(bundleID: first.bundleID, processID: 456)))
    }

    @Test func eitherEndCanStopADrag() async {
        let start = CGPoint(x: 20, y: 30), end = CGPoint(x: 90, y: 60)
        let clear = TargetInfo(bundleID: "com.example.notes")
        for stop in [TargetInfo(bundleID: "com.spotify.client", needsAccess: true),
                     TargetInfo(bundleID: "com.apple.Passwords"), TargetInfo(bundleID: "dev.claudeskydive.app")] {
            for point in [start, end] {
                var hits: [CGPoint] = []
                let target = await Engine.dragTarget(from: start, to: end, blocked: SafetyPolicy.defaultBlockedApps) { p in
                    hits.append(p)
                    return p == point ? stop : clear
                }
                #expect(target == stop)
                #expect(hits == (point == end ? [end] : [end, start]))
            }
        }
    }

    @Test func movesWithinTheSameDisplayOrStaysPut() {
        let visible = CGRect(x: -1200, y: 20, width: 1200, height: 800)
        let top = CGRect(x: -860, y: 740, width: 520, height: 80)
        let below = top.offsetBy(dx: 0, dy: -88)
        #expect(Overlay.panelDestination(top, in: visible, avoiding: []) == below)
        #expect(Overlay.panelDestination(top, in: visible, avoiding: [below]) == nil)
        #expect(Overlay.panelDestination(below, in: visible, avoiding: [below.offsetBy(dx: 0, dy: -88)]) == top)
        #expect(Overlay.panelDestination(top, in: top, avoiding: []) == nil)
    }
}

@Suite struct AccessQuestionTests {
    private let old = [7: CGRect(x: 0, y: 0, width: 460, height: 180)], new = CGRect(x: 500, y: 240, width: 460, height: 180)

    @Test func followsTheQuestionFromAskedToAnswered() {
        var q = AccessQuestion(before: Set(old.keys))
        q.look(old, elapsed: .seconds(1))
        #expect(q.stage == .asking)  // a window left over from something else is not this question
        q.look(old.merging([9: new]) { $1 }, elapsed: .seconds(1.2))
        #expect(q.stage == .shown(new))
        q.look(old, elapsed: .seconds(30))
        #expect(q.stage == .closed)
    }
    @Test func aFlickerIsNotAnAnswer() {
        var q = AccessQuestion(before: [])
        q.look([9: new], elapsed: .seconds(1))
        q.look([:], elapsed: .seconds(1.5))
        #expect(q.stage == .shown(new))
    }
    @Test func saysSoWhenMacOSShowsNothing() {
        var q = AccessQuestion(before: Set(old.keys))
        q.look(old, elapsed: .seconds(5))
        #expect(q.stage == .missing)
        q.look([9: new], elapsed: .seconds(6))  // late, but there
        #expect(q.stage == .shown(new))
    }
}

@Suite struct TypingTests {
    private let keys: [Character: Pilot.Key] = ["1": .init(code: 18, shift: false), "*": .init(code: 28, shift: true)]

    /// Calculator took only the "1" of "17*23=" when several characters shared a key press.
    @Test func everyCharacterGetsItsOwnKeyPress() {
        for text in ["17*23=", "17×23", "Zoë 👩‍👩‍👧 ok", "a\nb\tc", ""] {
            let s = Pilot.strokes(for: text, keys: keys)
            #expect(s.count == text.count && s.allSatisfy { $0.text.count == 1 } && s.map(\.text).joined() == text)
        }
    }
    @Test func usesTheRealKeyWhereThereIsOne() {
        let s = Pilot.strokes(for: "1*×", keys: keys)
        #expect(s.map(\.key) == [.init(code: 18, shift: false), .init(code: 28, shift: true), .init(code: 0, shift: false)])
    }
    @Test func accentKeysAreNotPressedForText() {
        let s = Pilot.strokes(for: "'", keys: ["'": .init(code: 39, shift: false, dead: true)])
        #expect(s.map(\.key) == [.init(code: 0, shift: false)])
    }

    /// Reads keys one at a time, the way Calculator does.
    final class Keypad: NSView {
        var typed = ""
        override func keyDown(with e: NSEvent) { if let c = e.characters?.first { typed.append(c) } }
    }
    /// Hands the app's own key events straight to a view. Nothing is sent to the rest of the Mac.
    @MainActor private func press(_ strokes: [Pilot.Stroke], into view: NSView) throws {
        for s in strokes {
            let down = try #require(Pilot.events(for: s, source: CGEventSource(stateID: .privateState))[0])
            view.keyDown(with: try #require(NSEvent(cgEvent: down)))
        }
    }
    @MainActor @Test func sharedKeyPressesLoseAllButTheFirst() throws {
        let pad = Keypad()
        try press([.init(key: .init(code: 0, shift: false), text: "17*23=")], into: pad)  // how it was sent before
        #expect(pad.typed == "1")
    }
    @MainActor @Test func aKeypadGetsEveryCharacter() throws {
        for text in ["17*23=", "3.5+(2-1)/4", "17×23"] {
            let pad = Keypad()
            try press(Pilot.strokes(for: text, keys: Pilot.keys()), into: pad)
            #expect(pad.typed == text)
        }
    }
    @MainActor @Test(arguments: [
        "The quick brown fox jumps over the lazy dog, 100% of the time! (\"Really?\") ~^`'",
        "Zoë ate crème brûlée in Ångström — “naïve”… ok",
        "e\u{301}a\u{308}n\u{303}",           // letters with separate accents
        "🪂 👍🏽 🇨🇦 👩‍👩‍👧 ❤️ 🏴󠁧󠁢󠁥󠁮󠁧󠁿",   // emoji made of several parts
        "漢字 かな 한글 Привет שלום",
    ])
    func aTextFieldGetsExactlyTheText(_ text: String) throws {
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
        w.contentView = view
        try press(Pilot.strokes(for: text, keys: Pilot.keys()), into: view)
        #expect(Array(view.string.unicodeScalars) == Array(text.unicodeScalars), "got \(view.string)")
    }
    @MainActor @Test func readsTheKeyboardLayout() {
        let k = Pilot.keys()
        #expect("abcxyz0123456789".allSatisfy { k[$0] != nil })
        #expect(Set("0123456789".compactMap { k[$0]?.code }).count == 10)
    }
}
