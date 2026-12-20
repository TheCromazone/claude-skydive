import Foundation
import Testing
@testable import SkydiveCore

private typealias C = FakeClaude

/// Keeps conversations between requests as Claude's API says it does, and refuses what the API refuses.
/// https://platform.claude.com/docs/en/build-with-claude/message-threads
private final class KeepingClaude: ModelClient, @unchecked Sendable {
    private struct Kept { var fixed: JSONValue, betas: Set<String>, messages: [JSONValue], isTaken = false }
    private let lock = NSLock()
    private var kept: [String: Kept] = [:]
    private var replies: [[C.Step]]
    private var _requests: [ModelRequest] = [], _seen: [[JSONValue]] = [], _broken: [String] = []
    /// What to answer the request with this number with, before Claude sees it.
    var fails: [Int: ModelError] = [:]
    /// A reply that was cut off counts as having gone on from the one before it.
    var countsCutOff = false
    /// It never keeps anything, and doesn't say so.
    var forgets = false

    init(_ replies: [[C.Step]]) { self.replies = replies }

    var requests: [ModelRequest] { lock.withLock { _requests } }
    /// The whole conversation, as Claude saw it at each request that was not refused.
    var seen: [[JSONValue]] { lock.withLock { _seen } }
    /// Requests the real API would have turned down as malformed.
    var broken: [String] { lock.withLock { _broken } }
    var steps: [String] { requests.map { $0.body["thread"]?["type"]?.string ?? "none" } }
    var sizes: [Int] { requests.map { $0.body["messages"]?.array?.count ?? 0 } }

    private static func fixed(_ r: ModelRequest) -> JSONValue {
        var b = r.body
        for k in ["system", "tools", "messages", "thread", "max_tokens", "stream", "speed"] { b[k] = nil }
        b["fallbacks"] = b["fallbacks"] == nil ? nil : true
        return b
    }

    func stream(_ r: ModelRequest) -> AsyncThrowingStream<JSONValue, any Error> {
        let answer: Result<(Int, [C.Step], [JSONValue]), ModelError> = lock.withLock {
            let n = _requests.count, new = r.body["messages"]?.array ?? [], step = r.body["thread"]?["type"]?.string
            _requests.append(r)
            if let e = fails[n] { return .failure(e) }
            if (step != nil) != r.betas.contains("message-threads-2026-08-12") { _broken.append("\(n): beta header") }
            var all = new
            if step == "continue" {
                if r.body["system"] != nil || r.body["tools"] != nil { _broken.append("\(n): system or tools sent again") }
                if new.first?["role"]?.string != "user" { _broken.append("\(n): starts with \(new.first?["role"]?.string ?? "nothing")") }
                guard let id = r.body["thread"]?["previous_message_id"]?.string, let k = kept[id] else { return .failure(.thread("thread_not_found", "Not found")) }
                if k.isTaken { return .failure(.thread("thread_already_continued", "Taken")) }
                if k.fixed != Self.fixed(r) || k.betas != Set(r.betas) { return .failure(.thread("thread_fingerprint_mismatch", "Differs")) }
                if countsCutOff { kept[id]!.isTaken = true }
                all = k.messages + new
            } else if r.body["system"] == nil || r.body["tools"] == nil { _broken.append("\(n): no system or tools") }
            if let p = historyProblem(all) { _broken.append("\(n): \(p)") }
            _seen.append(all)
            return .success((n, replies.isEmpty ? C.reply([C.text("Done.")]) : replies.removeFirst(), all))
        }
        return AsyncThrowingStream { c in
            let t = Task { [self] in
                do {
                    let (n, steps, all) = try answer.get()
                    var reply = MessageAssembler()
                    for s in steps {
                        switch s {
                        case .event(var e):
                            if e["type"]?.string == "message_start" { e["message"] = ["id": .string("msg\(n)"), "usage": ["input_tokens": 100]] }
                            _ = try reply.apply(e)
                            if reply.isComplete, r.body["thread"] != nil, !reply.isFromFallback {
                                lock.withLock {
                                    if let id = r.body["thread"]?["previous_message_id"]?.string { kept[id]?.isTaken = true }
                                    if !forgets { kept["msg\(n)"] = Kept(fixed: Self.fixed(r), betas: Set(r.betas), messages: all + [["role": "assistant", "content": .array(reply.content)]]) }
                                }
                            }
                            c.yield(e)
                        case .pause(let d): try await Task.sleep(for: d)
                        case .waitFor(let signal): for await _ in signal { break }
                        case .fail(let e): throw e
                        case .hang: try await Task.sleep(for: .seconds(60))
                        }
                    }
                    c.finish()
                } catch let e as ModelError { c.finish(throwing: e)
                } catch { c.finish(throwing: CancellationError()) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }
}

@Suite struct KeptConversations {
    private func start(_ claude: KeepingClaude, _ mac: FakeMac = FakeMac()) -> (Flight, Events) {
        let e = Events()
        var c = FlightConfig()
        c.keepsFrom = 0
        return (Flight(client: claude, cockpit: mac, config: c) { e.add($0) }, e)
    }
    private func say(_ f: Flight, _ text: String) async { await f.submit(text); await f.waitUntilIdle() }
    private func click(_ id: String, _ x: Int = 1) -> C.Block { C.computer(id, "left_click", ["coordinate": [.int(x), 1]]) }
    /// A reply that clicks and then never ends, until the person cuts in.
    private func endless(_ id: String, _ x: Int) -> [C.Step] { [C.start] + C.events(click(id, x), 0) + [.hang] }
    private func cutIn(_ f: Flight, _ mac: FakeMac, after step: String, _ text: String) async {
        while !mac.log.contains(step) { try? await Task.sleep(for: .milliseconds(5)) }
        await say(f, text)
    }

    @Test func onlyWhatIsNewIsSent() async {
        let claude = KeepingClaude([C.reply([C.thinking(), click("a")]), C.reply([click("b")]), C.reply([C.text("Ok.")]), C.reply([C.text("Again.")])])
        let (f, e) = start(claude)
        await say(f, "Do it")
        await say(f, "And again")
        #expect(claude.steps == ["create", "continue", "continue", "continue"] && claude.sizes == [1, 1, 1, 1])
        #expect(claude.broken == [] && e.ending == .finished("Again."))
        // Claude still saw all of it, exactly as the app remembers it.
        #expect(await claude.seen.last == Array(f.messages.dropLast()))
    }
    @Test func onlyALongConversationIsKept() async {
        let claude = KeepingClaude((0..<4).map { C.reply([click("\($0)")]) } + [C.reply([C.text("Ok.")])])
        let mac = FakeMac(), e = Events()
        var c = FlightConfig()
        c.keepsFrom = 20  // the stand-in pictures are 5 bytes, which is 6 in a request
        let f = Flight(client: claude, cockpit: mac, config: c) { e.add($0) }
        await say(f, "Do it")
        #expect(claude.steps == ["none", "none", "none", "create", "continue"] && claude.sizes == [1, 3, 5, 7, 1])
        #expect(claude.broken == [] && e.ending == .finished("Ok."))
        #expect(await claude.seen.last == Array(f.messages.dropLast()))
        // A new conversation starts small again.
        await f.reset()
        await say(f, "And this")
        #expect(claude.steps.last == "none")
    }
    @Test func aCutInGoesOnFromTheReplyBeforeIt() async {
        let claude = KeepingClaude([C.reply([click("a")]), endless("b", 2), C.reply([C.text("Left then.")]), C.reply([C.text("Yes.")])])
        let mac = FakeMac(), (f, e) = start(claude, mac)
        Task { await f.submit("Go right") }
        await cutIn(f, mac, after: "leftx1@2,1", "No, left")
        #expect(claude.steps == ["create", "continue", "continue"] && claude.sizes == [1, 1, 3])
        await say(f, "Good?")
        #expect(claude.steps.last == "continue" && claude.sizes.last == 1 && claude.broken == [] && e.ending == .finished("Yes."))
        #expect(await claude.seen.last == Array(f.messages.dropLast()))
    }
    @Test func aCutInTheAPIRefusesSendsEverythingAndIsNotTriedAgain() async {
        let claude = KeepingClaude([C.reply([click("a")]), endless("b", 2), C.reply([click("c")]), endless("d", 3), C.reply([C.text("Ok.")])])
        claude.countsCutOff = true
        let mac = FakeMac(), (f, e) = start(claude, mac)
        Task { await f.submit("Go right") }
        while !mac.log.contains("leftx1@2,1") { try? await Task.sleep(for: .milliseconds(5)) }
        await f.submit("No, left")
        await cutIn(f, mac, after: "leftx1@3,1", "Stop, up")
        // The first time it asks, is refused, and sends everything. The second time it sends everything at once.
        #expect(claude.steps == ["create", "continue", "continue", "create", "continue", "create"])
        #expect(claude.broken == [] && e.ending == .finished("Ok."))
        #expect(await claude.seen.last == Array(f.messages.dropLast()))
    }
    @Test func aLostConversationIsSentAgainOnceAndKeptAgain() async {
        let claude = KeepingClaude([C.reply([C.text("One.")]), C.reply([C.text("Two.")]), C.reply([C.text("Three.")])])
        claude.fails[1] = .thread("thread_not_found", "Not found")
        let (f, e) = start(claude)
        for t in ["1", "2", "3"] { await say(f, t) }
        #expect(claude.steps == ["create", "continue", "create", "continue"] && claude.sizes == [1, 1, 3, 1])
        #expect(claude.broken == [] && e.said.contains("Two.") && e.ending == .finished("Three."))
        #expect(!e.all.contains(.status("Reconnecting")))
    }
    @Test func whatTheAPICannotKeepIsSentWhole() async {
        let claude = KeepingClaude([])
        claude.forgets = true
        let (f, _) = start(claude)
        for i in 0..<5 { await say(f, "\(i)") }
        #expect(claude.steps == ["create", "continue", "create", "continue", "none", "none", "none"] && claude.broken == [])
        claude.forgets = false
        await f.reset()
        for i in 0..<2 { await say(f, "\(i)") }
        #expect(claude.steps.suffix(2) == ["create", "continue"])
    }
    @Test func accountsWithoutThisStillWork() async {
        for e in [ModelError.thread("thread_unsupported_request", "No"), .api(status: 400, type: "invalid_request_error", message: "Unknown beta", retryAfter: nil)] {
            let claude = KeepingClaude([])
            claude.fails[0] = e
            let (f, events) = start(claude)
            await say(f, "1")
            await say(f, "2")
            #expect(claude.steps == ["create", "none", "none"] && claude.broken == [] && events.ending == .finished("Done."))
        }
    }
    @Test func aBrokenConnectionSendsTheSameAgain() async {
        // The request got lost on the way.
        let lost = KeepingClaude([])
        lost.fails[1] = .network("Lost")
        let (f, e) = start(lost)
        for t in ["1", "2", "3"] { await say(f, t) }
        #expect(lost.steps == ["create", "continue", "continue", "continue"] && lost.sizes == [1, 1, 1, 1] && e.ending == .finished("Done."))

        // It had arrived after all, so the API won't take it twice. That is no sign that it can't keep the conversation.
        let late = KeepingClaude([])
        late.fails = [1: .network("Lost"), 2: .thread("thread_already_continued", "Taken")]
        let (g, d) = start(late)
        for t in ["1", "2", "3"] { await say(g, t) }
        #expect(late.steps == ["create", "continue", "continue", "create", "continue"] && d.ending == .finished("Done."))
        #expect(lost.broken == [] && late.broken == [])
    }
    @Test func anotherModelsReplyIsNotGoneOnFrom() async {
        var other = C.reply([C.text("From another model.")])
        other.insert(.event(["type": "message_delta", "delta": [:], "usage": ["iterations": [["type": "message"], ["type": "fallback_message"]]]]), at: other.count - 1)
        let claude = KeepingClaude([other, C.reply([C.text("Ok.")]), C.reply([C.text("Ok.")])])
        let (f, _) = start(claude)
        for t in ["1", "2", "3"] { await say(f, t) }
        #expect(claude.steps == ["create", "create", "continue"] && claude.sizes == [1, 3, 1] && claude.broken == [])
    }
    @Test func aRefusalIsLeftBehind() async {
        let claude = KeepingClaude([C.reply([C.text("Hi.")]), [C.start] + C.events(C.text("I"), 0) + C.end("refusal"), C.reply([C.text("Sure.")])])
        let (f, _) = start(claude)
        for t in ["1", "2", "3"] { await say(f, t) }
        #expect(claude.steps == ["create", "continue", "create"] && claude.sizes == [1, 1, 1] && claude.broken == [])
    }
    @Test func changingTheEffortSendsEverythingOnce() async {
        let claude = KeepingClaude([])
        let (f, _) = start(claude)
        await say(f, "1")
        var c = FlightConfig()
        c.effort = .high
        await f.update(c)
        await say(f, "2")
        await say(f, "3")
        #expect(claude.steps == ["create", "create", "continue"] && claude.sizes == [1, 3, 1] && claude.broken == [])
    }
    @Test func everyModelSendsTheSameTermsBothTimes() {
        for m in ClaudeModel.allCases {
            var c = FlightConfig()
            c.model = m
            let a = ModelRequest.build(config: c, messages: [], thread: .create), b = ModelRequest.build(config: c, messages: [], thread: .resume(after: "msg"))
            #expect(a.betas == b.betas && a.betas.contains("message-threads-2026-08-12"))
            for k in ["model", "thinking", "output_config", "cache_control", "fallbacks"] { #expect(a.body[k] == b.body[k]) }
            #expect(a.body["tools"] != nil && a.body["system"] != nil && b.body["tools"] == nil && b.body["system"] == nil)
            #expect(b.body["thread"] == ["type": "continue", "previous_message_id": "msg"])
            #expect(ModelRequest.build(config: c, messages: []).body["thread"] == nil)
        }
    }
}
