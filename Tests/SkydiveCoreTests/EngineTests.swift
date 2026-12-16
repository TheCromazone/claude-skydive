import Foundation
import Testing
@testable import SkydiveCore

private typealias C = FakeClaude

private func fly(_ claude: FakeClaude, _ mac: FakeMac = FakeMac(), say: String = "Do it", config: FlightConfig = FlightConfig()) async -> (Flight, Events) {
    let e = Events()
    let f = Flight(client: claude, cockpit: mac, config: config) { e.add($0) }
    await f.submit(say)
    await f.waitUntilIdle()
    return (f, e)
}

private func checkHistories(_ c: FakeClaude, _ location: SourceLocation = #_sourceLocation) {
    for (i, r) in c.requests.enumerated() {
        #expect(historyProblem(r.body["messages"]!.array!) == nil, "request \(i)", sourceLocation: location)
    }
}

@Suite struct Runner {
    let snap = Snapshot(jpeg: Data(), mapper: DisplayMapper(image: Size(1000, 600), display: Rect(0, 0, 2000, 1200)))
    func run(_ mac: FakeMac, _ calls: [ToolCall]) async -> [ToolOutcome] {
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        calls.forEach { c.yield(.call($0)) }
        c.finish()
        return await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap).run(s)
    }
    func call(_ id: String, _ name: String, _ input: JSONValue) -> ToolCall { ToolCall(id: id, name: name, toolset: "computer", input: input) }

    @Test func runsInOrderAndSkipsAfterAFailure() async {
        let mac = FakeMac()
        mac.failOn = "leftx1@2,2"
        let o = await run(mac, [call("1", "left_click", ["coordinate": [1, 1]]), call("2", "left_click", ["coordinate": [2, 2]]), call("3", "left_click", ["coordinate": [3, 3]])])
        #expect(o.map(\.isError) == [false, true, true])
        #expect(o[1].text == "It broke." && o[2].text == BatchRunner.skippedAfterFailure)
        #expect(mac.log == ["leftx1@1,1", "leftx1@2,2", "release", "release"])
    }
    @Test func refusesPointsOffThePicture() async {
        let mac = FakeMac()
        let o = await run(mac, [call("1", "left_click", ["coordinate": [1200, 1]])])
        #expect(o[0].isError && o[0].text.contains("outside the picture") && !mac.log.contains { $0.hasPrefix("left") })
    }
    @Test func stepsAsideWhenThePersonTakesOver() async {
        let mac = FakeMac()
        mac.onPerform = { _ in mac.touch() }
        let o = await run(mac, [call("1", "left_click", ["coordinate": [1, 1]]), call("2", "left_click", ["coordinate": [2, 2]])])
        #expect(!o[0].isError && o[1].isError && o[1].text == BatchRunner.personTookOver)
        #expect(!mac.log.contains("leftx1@2,2"))
    }
    @Test func waitsForAYesBeforeRiskySteps() async {
        for yes in [true, false] {
            let mac = FakeMac()
            mac.info = TargetInfo(appName: "Mail", bundleID: "com.example.mail", role: "AXButton", label: "Send")
            mac.answer = yes
            let o = await run(mac, [call("1", "left_click", ["coordinate": [1, 1]])])
            #expect(mac.log.first == "ask:Click “Send” in Mail?")
            #expect(mac.log.contains("leftx1@1,1") == yes && o[0].isError == !yes)
        }
    }
    private func locked(after n: Int?) -> FakeMac {
        let mac = FakeMac()
        mac.info = TargetInfo(appName: "Mail", bundleID: "com.example.mail", role: "AXButton", label: "Reply", needsAccess: true)
        mac.accessAfter = n
        return mac
    }
    private func patiently(_ mac: FakeMac, _ items: [BatchItem], patience: Duration = .seconds(5)) async -> [ToolOutcome] {
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        items.forEach { c.yield($0) }
        c.finish()
        return await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap, patience: patience).run(s)
    }
    @Test func waitsForMacOSToLetItIntoAnApp() async {
        let mac = locked(after: 2)
        let o = await patiently(mac, [.call(call("1", "left_click", ["coordinate": [1, 1]]))])
        #expect(!o[0].isError && mac.log == ["macOS asks:Mail", "leftx1@1,1"])
    }
    @Test func looksAtTheControlAgainOnceLetIn() async {
        let mac = locked(after: 1)
        mac.info.label = "Send"
        mac.answer = false
        let o = await patiently(mac, [.call(call("1", "left_click", ["coordinate": [1, 1]]))])
        #expect(o[0].isError && mac.log.prefix(2) == ["macOS asks:Mail", "ask:Click “Send” in Mail?"] && !mac.log.contains("leftx1@1,1"))
    }
    @Test func touchesNothingWithoutAccess() async {
        let mac = locked(after: nil)
        let own = ToolCall(id: "3", name: "read_controls", input: [:])
        for items: [BatchItem] in [[.call(call("1", "left_click", ["coordinate": [1, 1]]))], [.typing(id: "2", "hun"), .call(call("2", "type", ["text": "hunter2"]))], [.call(own)]] {
            let o = await patiently(mac, items, patience: .milliseconds(200))
            #expect(o[0].isError && o[0].text.contains("has not allowed Claude Skydive to control Mail"))
        }
        #expect(!mac.log.contains { $0.hasPrefix("left") || $0.hasPrefix("type:") })
        #expect(SafetyPolicy(asksBeforeRiskyActions: false).review(.type("x"), target: mac.info) != .allow)
    }
    @Test func stopEndsTheWaitForAccess() async {
        let mac = locked(after: nil), began = ContinuousClock.now
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        c.yield(.call(call("1", "left_click", ["coordinate": [1, 1]])))
        c.finish()
        let r = BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap)
        async let o = r.run(s)
        try? await Task.sleep(for: .milliseconds(200))
        await r.halt("Stopped.")
        #expect(await o[0].text == "Stopped." && ContinuousClock.now - began < .seconds(2))
    }
    @Test func holdsStillWhileEscCannotReachIt() async {
        let click = BatchItem.call(call("1", "left_click", ["coordinate": [1, 1]])), open = BatchItem.call(ToolCall(id: "2", name: "open", input: ["target": "Notes"]))
        let typing: [BatchItem] = [.typing(id: "3", "hel"), .call(call("3", "type", ["text": "hello"]))]
        for items in [[click], [open], typing] {
            let mac = FakeMac()
            mac.hiddenFor = nil
            let o = await patiently(mac, items, patience: .milliseconds(200))
            #expect(o[0].isError && o[0].text == SafetyPolicy.keysHidden && mac.log.allSatisfy { $0 == "release" })
        }
        // Once the person is done, the screen is no longer what Claude saw.
        let mac = FakeMac()
        mac.hiddenFor = 2
        let o = await patiently(mac, [click, .call(call("4", "left_click", ["coordinate": [2, 2]]))])
        #expect(o[0].text == BatchRunner.passwordWasOpen && o[1].isError && !mac.log.contains { $0.hasPrefix("left") })
    }
    @Test func leavesPasswordFieldsToThePerson() async {
        let mac = FakeMac()
        mac.info = TargetInfo(appName: "Mail", bundleID: "com.example.mail", role: "AXTextField", isSecure: true)
        let o = await run(mac, [call("1", "left_click", ["coordinate": [1, 1]])])
        #expect(o[0].isError && o[0].text.contains("password field") && !mac.log.contains { $0.hasPrefix("left") })
    }
    @Test func stopEndsAWait() async {
        let began = ContinuousClock.now
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        c.yield(.call(call("1", "wait", ["duration": 20])))
        c.finish()
        let r = BatchRunner(cockpit: FakeMac(), policy: SafetyPolicy(), snapshot: snap)
        async let o = r.run(s)
        try? await Task.sleep(for: .milliseconds(200))
        await r.halt("Stopped.")
        #expect(await o[0].text == "Stopped." && ContinuousClock.now - began < .seconds(2))
    }
    @Test func neverAsksMacOSAboutABlockedApp() async {
        let mac = locked(after: 0)
        mac.info.bundleID = "com.apple.Passwords"
        let o = await patiently(mac, [.call(call("1", "left_click", ["coordinate": [1, 1]]))])
        #expect(o[0].isError && o[0].text.contains("blocked list") && !mac.log.contains { $0.hasPrefix("macOS asks") })
    }
    @Test func neverTypesIntoPasswordFields() async {
        let mac = FakeMac()
        mac.info = TargetInfo(appName: "Safari", bundleID: "com.apple.Safari", role: "AXTextField", isSecure: true)
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        c.yield(.typing(id: "1", "hun"))
        c.yield(.call(call("1", "type", ["text": "hunter2"])))
        c.finish()
        let o = await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap).run(s)
        #expect(o[0].isError && !mac.log.contains { $0.hasPrefix("type:") })
    }
    @Test func holdsTheSendingPartOfStreamedText() async {
        let mac = FakeMac()
        mac.info = TargetInfo(appName: "Messages", bundleID: "com.apple.MobileSMS", role: "AXTextField")
        mac.answer = false
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        for t in ["Hel", "lo\nBye", " now"] { c.yield(.typing(id: "1", t)) }
        c.yield(.call(call("1", "type", ["text": "Hello\nBye now"])))
        c.finish()
        let o = await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap).run(s)
        #expect(mac.log.filter { $0.hasPrefix("type:") } == ["type:Hel", "type:lo"])
        #expect(mac.log.contains { $0.hasPrefix("ask:Type and send") } && o[0].isError)
    }
    @Test func streamedTextIsTypedExactlyOnce() async {
        let mac = FakeMac()
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        for t in ["Dear ", "Ana", ",\nHow are", " you?"] { c.yield(.typing(id: "1", t)) }
        c.yield(.call(call("1", "type", ["text": "Dear Ana,\nHow are you?"])))
        c.finish()
        _ = await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap).run(s)
        #expect(mac.log.filter { $0.hasPrefix("type:") }.map { $0.dropFirst(5) }.joined() == "Dear Ana,\nHow are you?")
    }
    @Test func runsOwnTools() async {
        let mac = FakeMac()
        func own(_ id: String, _ n: String, _ i: JSONValue) -> ToolCall { ToolCall(id: id, name: n, input: i) }
        let o = await run(mac, [own("1", "open", ["target": "Notes"]), own("2", "draw", ["shapes": [["kind": "circle", "at": [5, 5]]]]), own("3", "read_controls", [:]),
                                own("4", "switch_display", ["display": 2]), own("5", "ask_person", ["question": "OK?"]), own("6", "nope", [:])])
        #expect(o.map(\.isError) == [false, false, false, false, false, true])
        #expect(o[2].text.contains("Button") && mac.log.prefix(4) == ["open:Notes", "draw:1", "display:2", "ask:OK?"])
    }
}

@Suite struct Flights {
    @Test func actsBeforeTheReplyIsFinished() async throws {
        // The reply takes 600 ms in all, but its first click is complete almost at once.
        let blocks = [C.computer("a", "left_click", ["coordinate": [1, 1]]), C.computer("b", "type", ["text": "hi"]), C.computer("c", "key", ["text": "Return"])]
        let claude = FakeClaude([C.reply(blocks, gap: .milliseconds(200)), C.reply([C.text("All set.")])])
        let mac = FakeMac()
        let (_, e) = await fly(claude, mac)
        let first = try #require(e.all.compactMap { if case .firstAction(let s) = $0 { return s }; return nil }.first)
        #expect(first < 0.15, "first action after \(first)s")
        #expect(mac.log == ["look", "leftx1@1,1", "type:hi", "key:Returnx1", "look settled", "release"])
        #expect(e.ending == .finished("All set."))
        checkHistories(claude)
        let results = claude.requests[1].body["messages"]!.array!.last!["content"]!.array!
        #expect(results.count == 3 && results.allSatisfy { $0["toolset_name"] == "computer" })
        // Only the last result carries the new picture.
        #expect(results[0]["content"]!.array!.count == 1 && results[2]["content"]!.array!.count == 3)
    }
    @Test func failedLastStepKeepsThePictureOutsideTheResult() async {
        let claude = FakeClaude([C.reply([C.computer("a", "left_click", ["coordinate": [1, 1]])]), C.reply([C.text("Hm.")])])
        let mac = FakeMac()
        mac.failOn = "leftx1@1,1"
        _ = await fly(claude, mac)
        checkHistories(claude)
        let content = claude.requests[1].body["messages"]!.array!.last!["content"]!.array!
        #expect(content[0]["is_error"] == true && content.last?["type"] == "image")
    }
    @Test func historyOnlyGrows() async {
        let claude = FakeClaude([C.reply([C.thinking(), C.computer("a", "left_click", ["coordinate": [1, 1]])]), C.reply([C.computer("b", "wait", ["duration": 0])]), C.reply([C.text("Ok.")]),
                                 C.reply([C.text("Again.")])])
        let (f, _) = await fly(claude)
        await f.submit("And again")
        await f.waitUntilIdle()
        checkHistories(claude)
        for (a, b) in zip(claude.requests, claude.requests.dropFirst()) {
            let x = a.body["messages"]!.array!, y = b.body["messages"]!.array!
            #expect(Array(y.prefix(x.count)) == x)
            #expect(a.body["tools"] == b.body["tools"] && a.body["system"] == b.body["system"])
        }
    }
    @Test func aNewMessageSteersTheReplyInProgress() async {
        let slow: [C.Step] = [C.start] + C.events(C.computer("a", "left_click", ["coordinate": [1, 1]]), 0) + [.hang]
        let claude = FakeClaude([slow, C.reply([C.text("Going left instead.")])])
        let mac = FakeMac(), e = Events()
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.submit("Go right")
        while !mac.log.contains("leftx1@1,1") { try? await Task.sleep(for: .milliseconds(5)) }
        let t = ContinuousClock.now
        await f.submit("No, left")
        await f.waitUntilIdle()
        #expect(ContinuousClock.now - t < .seconds(1))
        #expect(claude.requests.count == 2 && e.ending == .finished("Going left instead."))
        checkHistories(claude)
        let last = claude.requests[1].body["messages"]!.array!.last!["content"]!.array!
        #expect(last.last?["text"] == "The person says: No, left")
    }
    @Test func steeringSkipsStepsNotYetRun() async {
        let claude = FakeClaude([C.reply([C.computer("a", "left_click", ["coordinate": [1, 1]]), C.computer("b", "left_click", ["coordinate": [2, 2]])]), C.reply([C.text("Ok.")])])
        let mac = FakeMac(), e = Events()
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        mac.onPerform = { s in if s == "leftx1@1,1" { await f.submit("Wait, stop there") } }
        await f.submit("Go")
        await f.waitUntilIdle()
        #expect(!mac.log.contains("leftx1@2,2"))
        checkHistories(claude)
    }
    @Test func stopIsQuickAndLeavesAValidConversation() async {
        let slow: [C.Step] = [C.start] + C.events(C.computer("a", "left_click", ["coordinate": [1, 1]]), 0) + [.hang]
        let claude = FakeClaude([slow, C.reply([C.text("Back.")])])
        let mac = FakeMac(), e = Events()
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.submit("Go")
        while !mac.log.contains("leftx1@1,1") { try? await Task.sleep(for: .milliseconds(5)) }
        let t = ContinuousClock.now
        await f.stop()
        #expect(ContinuousClock.now - t < .milliseconds(500) && e.ending == .stopped && mac.log.contains("release"))
        #expect(await !f.isBusy)
        await f.submit("Carry on")
        await f.waitUntilIdle()
        checkHistories(claude)
        #expect(e.ending == .finished("Back."))
    }
    @Test func stopDuringALongActionEndsIt() async {
        let claude = FakeClaude([C.reply([C.computer("a", "left_click", ["coordinate": [1, 1]])])])
        let mac = FakeMac(), e = Events()
        mac.delay = .milliseconds(300)
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.submit("Go")
        while !mac.log.contains("leftx1@1,1") { try? await Task.sleep(for: .milliseconds(5)) }
        await f.stop()
        #expect(e.ending == .stopped && claude.requests.count == 1)
    }
    @Test func retriesBeforeAnythingHappenedButNotAfter() async {
        let busy = ModelError.api(status: 529, type: "overloaded_error", message: "Overloaded", retryAfter: nil)
        let ok = FakeClaude([[.fail(busy)], C.reply([C.text("Hi.")])])
        #expect(await fly(ok).1.ending == .finished("Hi.") && ok.requests.count == 2)

        let late = FakeClaude([[C.start] + C.events(C.computer("a", "left_click", ["coordinate": [1, 1]]), 0) + [.pause(.milliseconds(60)), .fail(busy)]])
        let mac = FakeMac()
        let (_, e) = await fly(late, mac)
        #expect(late.requests.count == 1 && mac.log.filter { $0 == "leftx1@1,1" }.count == 1)
        #expect(e.ending == .failed("Claude is busy right now. Try again in a moment."))
    }
    @Test func aFailureDoesNotPoisonTheConversation() async {
        let bad = ModelError.api(status: 400, type: "invalid_request_error", message: "Nope", retryAfter: nil)
        let claude = FakeClaude([[.fail(bad)], C.reply([C.text("Fine.")])])
        let (f, e) = await fly(claude)
        #expect(e.ending == .failed("Nope"))
        await f.submit("Try again")
        await f.waitUntilIdle()
        #expect(e.ending == .finished("Fine."))
        checkHistories(claude)
    }
    @Test func refusalStartsClean() async {
        let claude = FakeClaude([[C.start] + C.events(C.text("I"), 0) + C.end("refusal"), C.reply([C.text("Sure.")])])
        let (f, e) = await fly(claude)
        #expect(e.ending == .finished("Claude can’t help with that one."))
        await f.submit("Something else")
        await f.waitUntilIdle()
        #expect(claude.requests[1].body["messages"]!.array!.count == 1 && e.ending == .finished("Sure."))
    }
    @Test func stopsAtTheTurnLimit() async {
        var c = FlightConfig()
        c.turnLimit = 3
        let claude = FakeClaude((0..<10).map { C.reply([C.computer("t\($0)", "wait", ["duration": 0])]) })
        let (f, e) = await fly(claude, config: c)
        #expect(claude.requests.count == 3)
        if case .finished(let t) = e.ending { #expect(t.contains("keep going")) } else { Issue.record("no check-in") }
        await f.submit("keep going")
        await f.waitUntilIdle()
        checkHistories(claude)
    }
    @Test func longSessionsStartFreshWithARecap() async {
        let claude = FakeClaude([])
        let (f, _) = await fly(claude, say: "First thing")
        for i in 0..<Flight.picturesPerConversation { await f.submit("Number \(i)"); await f.waitUntilIdle() }
        let last = claude.requests.last!.body["messages"]!.array!
        #expect(last.count == 1)
        #expect(last[0]["content"]!.array!.contains { ($0["text"]?.string ?? "").contains("Earlier in this session") })
        checkHistories(claude)
    }
    @Test func requestsFollowTheModelsRules() throws {
        for m in ClaudeModel.allCases {
            var c = FlightConfig()
            c.model = m
            c.fastMode = true
            let r = ModelRequest.build(config: c, messages: [])
            #expect(r.body["tools"]!.array![0] == ["type": "computer_toolset_20260801"])
            #expect(r.body["thinking"]?["type"] == "adaptive")
            #expect((r.body["speed"] != nil) == m.hasFastMode)
            #expect((r.body["fallbacks"] != nil) == (m != .haiku) && r.betas.isEmpty == (m == .haiku))
            #expect(r.body["temperature"] == nil && r.body["tool_choice"] == nil)
        }
    }
}

@Suite struct MCP {
    func session(_ mac: FakeMac, allow: Bool = true, asked: Events = Events()) -> MCPSession {
        MCPSession(cockpit: mac, policy: { SafetyPolicy() }, hooks: .init(authorize: { asked.add(.say($0)); return allow }, status: { _ in }))
    }
    func ask(_ s: MCPSession, _ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
        let line = String(decoding: try (["jsonrpc": "2.0", "id": 1, "method": .string(method), "params": params] as JSONValue).encoded(), as: UTF8.self)
        return try #require(await s.handle(line))
    }
    func call(_ s: MCPSession, _ name: String, _ args: JSONValue = [:]) async throws -> JSONValue {
        try #require(try await ask(s, "tools/call", ["name": .string(name), "arguments": args])["result"])
    }

    @Test func shakesHands() async throws {
        let s = session(FakeMac())
        let r = try await ask(s, "initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "claude-code"]])
        #expect(r["result"]?["protocolVersion"] == "2025-06-18" && r["id"] == 1)
        #expect(await s.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(try await ask(s, "ping")["result"] == [:])
        #expect(try await ask(s, "tools/list")["result"]?["tools"]?.array?.count == 2)
        #expect(try await ask(s, "nope")["error"]?["code"] == -32601)
        #expect(await s.handle("garbage")?["error"]?["code"] == -32700)
    }
    @Test func asksThePersonOnceAndOnlyWhenNeeded() async throws {
        let asked = Events(), s = session(FakeMac(), asked: asked)
        _ = try await ask(s, "initialize", ["clientInfo": ["name": "claude-code"]])
        _ = try await ask(s, "tools/list")
        #expect(asked.all.isEmpty)
        _ = try await call(s, "look")
        _ = try await call(s, "look")
        #expect(asked.all == [.say("claude-code")])
        await s.stop()
        _ = try await call(s, "look")
        #expect(asked.all.count == 2)
    }
    @Test func aNoMeansNothingIsSeen() async throws {
        let mac = FakeMac(), s = session(mac, allow: false)
        let r = try await call(s, "look")
        #expect(r["isError"] == true && mac.log.isEmpty && !r["content"]!.array!.contains { $0["type"] == "image" })
    }
    @Test func actsAndReturnsANewPicture() async throws {
        let mac = FakeMac(), s = session(mac)
        #expect(try await call(s, "act", ["steps": [["action": "left_click", "coordinate": [1, 1]]]])["isError"] == true)  // has not looked yet
        _ = try await call(s, "look")
        let r = try await call(s, "act", ["steps": [["action": "open", "target": "Notes"], ["action": "left_click", "coordinate": [1, 1]], ["action": "type", "text": "hi"]]])
        #expect(r["isError"] == nil && r["content"]!.array!.last?["type"] == "image")
        #expect(Array(mac.log.suffix(4)) == ["open:Notes", "leftx1@1,1", "type:hi", "look settled"])
        let bad = try await call(s, "act", ["steps": [["action": "left_click", "coordinate": [9999, 1]], ["action": "type", "text": "hi"]]])
        #expect(bad["isError"] == true && bad["content"]!.array![0]["text"]!.string!.contains("Not executed"))
    }
}
