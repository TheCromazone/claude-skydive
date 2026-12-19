import Foundation
import Testing
@testable import SkydiveCore

private typealias C = FakeClaude

private func fly(_ claude: FakeClaude, _ mac: FakeMac = FakeMac(), say: [String], config: FlightConfig = FlightConfig()) async -> (Flight, Events) {
    let e = Events()
    let f = Flight(client: claude, cockpit: mac, config: config) { e.add($0) }
    for s in say {
        await f.submit(s)
        await f.waitUntilIdle()
    }
    return (f, e)
}

private func said(to claude: FakeClaude, request n: Int) -> String {
    (claude.requests[n].body["messages"]?.array?.last?["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
}

private func describe(_ c: InstantCommand?) -> String {
    switch c?.step {
    case .scroll(let d, let n): return "scroll:\(d.rawValue):\(n)"
    case .key(let k): return "key:\(k)"
    case .open(let t): return "open:\(t)"
    case .clearDrawings: return "clear"
    case nil: return "claude"
    }
}

@Suite struct Instant {
    @Test(arguments: [
        ("scroll down", "scroll:down:10"), ("  Scroll   down. ", "scroll:down:10"), ("please scroll up a bit", "scroll:up:4"),
        ("scroll right 7", "scroll:right:7"), ("scroll down a lot", "scroll:down:30"), ("scroll down 900", "scroll:down:50"),
        ("scroll to the top", "key:home"), ("page down", "key:page_down"), ("Next tab", "key:ctrl+tab"), ("zoom in please", "key:cmd+equal"),
        ("press cmd+shift+t", "key:cmd+shift+t"), ("press command shift t", "key:command+shift+t"), ("Press the Escape key.", "key:escape"),
        ("press page down", "key:page_down"), ("press cmd++", "key:cmd++"), ("press return", "key:return"),
        ("open Safari", "open:Safari"), ("open the Notes app", "open:Notes"), ("Open Visual Studio Code.", "open:Visual Studio Code"),
        ("open github.com/trending", "open:github.com/trending"), ("open https://example.com/A?b=1", "open:https://example.com/A?b=1"),
        ("open ~/Documents/My Notes", "open:~/Documents/My Notes"), ("clear the drawings", "clear"),
    ])
    func understandsWholeRequests(_ words: String, _ step: String) { #expect(describe(InstantCommand.parse(words)) == step) }

    /// Anything less certain is for Claude. So is everything that would close, quit, undo or type.
    @Test(arguments: [
        "scroll", "scroll down until you see the total", "scroll down 0", "scroll sideways", "scroll down and click Next",
        "press send", "press the blue button", "press shift", "press play", "press tab 3 times", "press",
        "open", "open budget.xlsx", "open report.pdf", "open notes.app", "open v1.2", "open the last email from Ana",
        "open Safari and search for cats", "open mailto:a@example.com", "open file:///etc/hosts", "open javascript:alert(1)",
        "open x-apple.systempreferences:com.apple.preference.security", "open localhost:3000",
        "undo", "copy that", "close tab", "quit", "delete this", "type hello", "go back", "stop", "keep going",
        "again", "more", "a bit more", "what is on screen?", "next tab and then close it", "",
    ])
    func leavesTheRestToClaude(_ words: String) { #expect(InstantCommand.parse(words) == nil) }

    @Test func repeatsOnlyWhatCameJustBefore() {
        let scroll = InstantCommand.parse("scroll down")
        #expect(InstantCommand.parse("again", last: scroll) == scroll)
        #expect(describe(InstantCommand.parse("more", last: scroll)) == "scroll:down:10")
        #expect(describe(InstantCommand.parse("a little more", last: scroll)) == "scroll:down:5")
        #expect(InstantCommand.parse("more", last: InstantCommand.parse("next tab")) == nil)
        #expect(InstantCommand.mayBeOne("again") && InstantCommand.mayBeOne("Scroll up.") && !InstantCommand.mayBeOne("more") && !InstantCommand.mayBeOne("book a flight"))
    }

    @Test func saysWhatItDid() {
        #expect(InstantCommand.parse("press cmd+shift+t")?.done == "Pressed ⇧⌘T.")
        #expect(InstantCommand.parse("scroll up")?.done == "Scrolled up.")
        #expect(InstantCommand.parse("open Safari")?.done == "")
    }
}

@Suite struct InstantFlights {
    @Test func runsWithoutClaude() async {
        let claude = C([]), mac = FakeMac()
        let (_, e) = await fly(claude, mac, say: ["scroll down"])
        #expect(claude.requests.isEmpty)
        #expect(e.ending == .finished("Scrolled down."))
        #expect(mac.log.first == "look" && mac.log.contains { $0.hasPrefix("scroll(") && $0.contains("amount: 10") && $0.contains("at: nil") })
        #expect(e.all.contains { if case .firstAction = $0 { return true }; return false })
    }

    @Test(arguments: [true, false]) func passesTheSameChecks(_ yes: Bool) async {
        let claude = C([]), mac = FakeMac()
        mac.info = TargetInfo(appName: "Terminal", bundleID: "com.apple.Terminal", role: "AXTextArea")
        mac.answer = yes
        let (_, e) = await fly(claude, mac, say: ["press return"])
        #expect(mac.log.contains("ask:Run the command in Terminal?"))
        #expect(mac.log.contains("key:Returnx1") == yes)
        #expect(e.ending == .finished(yes ? "Pressed Return." : "OK, I left it."))
        #expect(claude.requests.isEmpty)
    }

    @Test func aBlockIsFinal() async {
        let claude = C([]), mac = FakeMac()
        mac.info = TargetInfo(appName: "1Password", bundleID: "com.1password.1password", role: "AXWindow")
        let (_, e) = await fly(claude, mac, say: ["scroll down"])
        guard case .failed(let why) = e.ending else { Issue.record("should fail"); return }
        #expect(why.contains("blocked list") && claude.requests.isEmpty && !mac.log.contains { $0.hasPrefix("scroll(") })
    }

    @Test func leavesItWhenThePersonHasTheMouse() async {
        let claude = C([]), mac = FakeMac()
        mac.onReview = { mac.touch() }  // they move while the app looks up what is under the pointer
        let (_, e) = await fly(claude, mac, say: ["next tab"])
        #expect(e.ending == .finished("You’re using the mouse or keyboard, so I left it."))
        #expect(claude.requests.isEmpty && !mac.log.contains { $0.hasPrefix("key:") })
    }

    @Test func opensWhatTheMacKnows() async {
        let claude = C([]), mac = FakeMac()
        let (_, e) = await fly(claude, mac, say: ["open Safari"])
        #expect(mac.log.contains("open:Safari") && claude.requests.isEmpty)
        #expect(e.ending == .finished("Safari is in front."))
    }

    @Test func whatTheMacDoesNotKnowGoesToClaude() async throws {
        let claude = C([C.reply([C.text("Which budget do you mean?")])]), mac = FakeMac()
        mac.failOn = "open:Budget"
        let (_, e) = await fly(claude, mac, say: ["open Budget"])
        try #require(claude.requests.count == 1)
        #expect(said(to: claude, request: 0).hasSuffix("The person says: open Budget"))
        #expect(e.ending == .finished("Which budget do you mean?"))
        #expect(historyProblem(claude.requests[0].body["messages"]!.array!) == nil)
    }

    @Test func againRepeatsAndOnlyWhenThereIsSomething() async {
        let claude = C([]), mac = FakeMac()
        let (_, e) = await fly(claude, mac, say: ["scroll down", "again", "a little more"])
        #expect(claude.requests.isEmpty && e.ending == .finished("Scrolled down."))
        #expect(mac.log.filter { $0.hasPrefix("scroll(") }.map { $0.contains("amount: 10") } == [true, true, false])
        let other = C([])
        _ = await fly(other, say: ["again"])
        #expect(other.requests.count == 1)
    }

    @Test func aimsAtTheMiddleWhenOurPanelIsUnderThePointer() async {
        let claude = C([]), mac = FakeMac()
        mac.infoFor = { action in
            if case .scroll(_, _, nil, _) = action { return TargetInfo(appName: "Claude Skydive", bundleID: "dev.claudeskydive.app", role: "AXWindow") }
            return TargetInfo(appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea")
        }
        let (_, e) = await fly(claude, mac, say: ["scroll up"])
        #expect(e.ending == .finished("Scrolled up."))
        #expect(mac.log.contains { $0.hasPrefix("scroll(") && $0.contains("x: 500.0, y: 300.0") })
    }

    @Test func claudeIsToldWhatRanWithoutIt() async throws {
        let claude = C([C.reply([C.text("Hello.")]), C.reply([C.text("You are further down the page now.")])]), mac = FakeMac()
        _ = await fly(claude, mac, say: ["Say hello", "scroll down", "Where am I?"])
        try #require(claude.requests.count == 2)
        let second = said(to: claude, request: 1)
        #expect(second.contains("without you: “scroll down”: Scrolled down.") && second.hasSuffix("The person says: Where am I?"))
        #expect(historyProblem(claude.requests[1].body["messages"]!.array!) == nil)
        // In a fresh conversation the recap carries it instead.
        let fresh = C([C.reply([C.text("Further down.")])])
        _ = await fly(fresh, say: ["scroll down", "Where am I?"])
        #expect(said(to: fresh, request: 0).contains("Earlier in this session: person: scroll down | you: Scrolled down."))
    }

    @Test func aMessageWhileItRunsStillReachesClaude() async throws {
        let claude = C([C.reply([C.text("Clicked it.")])]), mac = FakeMac(), e = Events()
        mac.delay = .milliseconds(150)
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.submit("scroll down")
        await f.submit("Now tell me what you see")
        await f.waitUntilIdle()
        try #require(claude.requests.count == 1)
        #expect(said(to: claude, request: 0).hasSuffix("The person says: Now tell me what you see"))
        #expect(e.ending == .finished("Clicked it."))
    }

    @Test func stopStopsIt() async {
        let claude = C([]), mac = FakeMac(), e = Events()
        mac.delay = .seconds(5)
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.submit("press cmd+t")
        try? await Task.sleep(for: .milliseconds(50))
        await f.stop()
        #expect(e.ending == .stopped && claude.requests.isEmpty)
        #expect(mac.log.last == "release")
    }

    @Test func canBeTurnedOff() async {
        let claude = C([]), mac = FakeMac()
        var config = FlightConfig()
        config.instantCommands = false
        _ = await fly(claude, mac, say: ["scroll down"], config: config)
        #expect(claude.requests.count == 1 && !mac.log.contains { $0.hasPrefix("scroll(") })
    }
}

@Suite struct ShowMode {
    let snap = Snapshot(jpeg: Data(), mapper: DisplayMapper(image: Size(1000, 600), display: Rect(0, 0, 2000, 1200)), watch: 0)
    let show = SafetyPolicy(showOnly: true)

    @Test func refusesEveryStepThatActs() throws {
        let notes = TargetInfo(appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea")
        let acting: [ComputerAction] = [
            .click(button: .left, count: 1, at: Point(1, 1), modifiers: []), .type("hi"), .key(try .parse("cmd+s"), times: 1), .move(Point(1, 1)),
            .scroll(.down, amount: 3, at: nil, modifiers: []), .drag(from: Point(1, 1), to: Point(2, 2), modifiers: []), .mouseDown, .hold(try .parse("shift"), seconds: 1),
        ]
        for a in acting { #expect(show.review(a, target: notes) == .block(SafetyPolicy.showOnlyText), "\(a)") }
        for a in [ComputerAction.screenshot, .zoom(x0: 0, y0: 0, x1: 5, y1: 5), .cursorPosition, .wait(seconds: 1)] { #expect(show.review(a, target: notes) == .allow) }
        #expect(SafetyPolicy().review(acting[0], target: notes) == .allow)
    }

    @Test func stillLooksDrawsAndReads() async {
        let mac = FakeMac()
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        c.yield(.call(ToolCall(id: "1", name: "draw", input: ["shapes": [["kind": "circle", "at": [10, 10], "radius": 5]]])))
        c.yield(.call(ToolCall(id: "2", name: "read_controls", input: [:])))
        c.yield(.call(ToolCall(id: "3", name: "zoom", toolset: "computer", input: ["region": [0, 0, 10, 10]])))
        c.yield(.call(ToolCall(id: "4", name: "open", input: ["target": "Safari"])))
        c.yield(.call(ToolCall(id: "5", name: "draw", input: ["clear": true])))
        c.finish()
        let o = await BatchRunner(cockpit: mac, policy: show, snapshot: snap).run(s)
        #expect(o.map(\.isError) == [false, false, false, true, true])
        #expect(o[3].text == SafetyPolicy.showOnlyText && o[4].text == BatchRunner.skippedAfterFailure)
        #expect(mac.log.contains("draw:1") && mac.log.contains("outline") && mac.log.contains("zoom") && !mac.log.contains("open:Safari"))
    }

    @Test func tellsClaudeAndStartsAFreshConversation() async {
        var config = FlightConfig()
        func system(_ c: FlightConfig) -> String { ModelRequest.build(config: c, messages: []).body["system"]?.string ?? "" }
        #expect(!system(config).contains("Show mode"))
        config.customInstructions = "Call me Sam."
        config.policy.showOnly = true
        #expect(system(config).contains("turned on Show mode") && system(config).hasSuffix("Call me Sam."))

        let claude = C([C.reply([C.text("One.")]), C.reply([C.text("Two.")])]), e = Events()
        let f = Flight(client: claude, cockpit: FakeMac()) { e.add($0) }
        await f.submit("First")
        await f.waitUntilIdle()
        await f.update(config)
        await f.submit("Second")
        await f.waitUntilIdle()
        #expect(claude.requests.count == 2 && claude.requests[1].body["messages"]?.array?.count == 1)
    }

    @Test func holdsInstantCommandsToo() async {
        let claude = C([]), mac = FakeMac()
        var config = FlightConfig()
        config.policy.showOnly = true
        let (_, e) = await fly(claude, mac, say: ["scroll down", "open Safari"], config: config)
        #expect(e.all.filter { $0 == .failed(SafetyPolicy.showOnlyText) }.count == 2)
        #expect(claude.requests.isEmpty && !mac.log.contains { $0.hasPrefix("scroll(") || $0.hasPrefix("open:") })
    }
}

@Suite struct ReadinessTests {
    func ready(accessibility: Bool = true, screen: Bool = true, input: Bool = true, account: Readiness.Account = .console,
               connections: Bool = false, show: Bool = false, stable: Bool = true) -> Readiness {
        Readiness(app: "1.0.0", macOS: "27.0.1", checked: Date(timeIntervalSince1970: 1_800_000_000), accessibility: accessibility, screenRecording: screen,
                  inputMonitoring: input, account: account, connections: connections, showMode: show, stableSignature: stable)
    }

    @Test func namesWhatIsMissingAndWhereToFixIt() {
        #expect(ready().isReady && ready().notes.isEmpty)
        let bare = ready(accessibility: false, screen: false, input: false, account: .none)
        #expect(bare.problems.count == 3 && !bare.isReady)  // Input Monitoring only matters once it may control at all
        #expect(bare.problems[0].contains(SafetyPolicy.controlPane) && bare.problems[1].contains("Screen & System Audio Recording"))
        #expect(ready(input: false).problems.first?.contains("Input Monitoring") == true)
        // With no account of its own, a connected Claude app is enough.
        #expect(ready(account: .none, connections: true).isReady && ready(account: .none, connections: true).notes.count == 1)
        #expect(ready(show: true, stable: false).isReady && ready(show: true, stable: false).notes.count == 2)
    }

    @Test func isWrittenForThisUserOnlyAndReadBack() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let r = ready(screen: false)
        try r.write(to: Readiness.url(in: folder))
        #expect(Readiness.read(from: Readiness.url(in: folder)) == r)
        let mode = try FileManager.default.attributesOfItem(atPath: Readiness.url(in: folder).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let keys = try #require(try JSONValue.parse(r.json()).object).keys.sorted()
        #expect(keys == ["accessibility", "account", "app", "checked", "connections", "inputMonitoring", "macOS", "notes", "problems",
                         "screenRecording", "showMode", "stableSignature"])
        var later = r
        later.checked = .now
        #expect(later.same(as: r) && !later.same(as: ready()))
    }

    @Test func theDoctorOnlySaysReadyForAnOpenApp() {
        #expect(Doctor.result(ready(), running: true).ready && Doctor.text(Doctor.result(ready(), running: true)).hasSuffix("Ready."))
        let closed = Doctor.result(ready(), running: false)
        #expect(!closed.ready && Doctor.text(closed).contains("is not open"))
        let broken = Doctor.result(ready(screen: false), running: true)
        #expect(!broken.ready && Doctor.text(broken).contains("To fix:") && Doctor.text(broken).hasSuffix("Not ready yet."))
        #expect(!Doctor.result(nil, running: false).ready && Doctor.text(Doctor.result(nil, running: false)).contains("has not been opened"))
        #expect(!Doctor.result(nil, running: true).ready && Doctor.text(Doctor.result(nil, running: true)).contains("older build"))
        #expect(Doctor.json(broken).contains("\"ready\" : false") && Doctor.json(broken).contains("\"screenRecording\" : false"))
    }
}
