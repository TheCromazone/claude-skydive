import Foundation
import Testing
@testable import SkydiveCore

/// Time that only passes when a test says so.
private final class HandClock: @unchecked Sendable {
    private let lock = NSLock()
    private var isDue = false, sleepers: [AsyncStream<Void>.Continuation] = [], _asked: [Duration] = []
    var asked: [Duration] { lock.withLock { _asked } }
    func sleep(_ d: Duration) async throws {
        let (time, feed) = AsyncStream<Void>.makeStream()
        let due = lock.withLock { () -> Bool in _asked.append(d); if !isDue { sleepers.append(feed) }; return isDue }
        if !due { for await _ in time {} }
        try Task.checkCancellation()
    }
    func set(due: Bool) {
        let woken = lock.withLock { () -> [AsyncStream<Void>.Continuation] in isDue = due; defer { if due { sleepers = [] } }; return due ? sleepers : [] }
        for s in woken { s.finish() }
    }
}

/// The app around a connected client, with its real timer but no windows.
@MainActor private final class Desk {
    let mac = FakeMac(), clock = HandClock(), refusals = Refusals()
    var guest: Requester?
    var log: [String] = [], asked = 0
    var whileStopping: (() async -> Void)?, whileBeginning: (() async -> Void)?, whileEnding: (() async -> Void)?, whileAsking: (() async -> Void)?
    private(set) var timer: WatchTimer!

    init() {
        timer = WatchTimer(.init(guest: { [unowned self] in guest }, start: { [unowned self] in mac.watch(); log.append("start") },
                                 pause: { [unowned self] in log.append("pause") },
                                 stop: { [unowned self] in log.append("stop"); mac.stopWatching(); await whileStopping?(); log.append("stopped") }),
                           sleep: { [clock] in try await clock.sleep($0) })
    }
    func session(_ id: String = "1", letIn: @escaping @Sendable () async -> Void = {}) -> MCPSession {
        MCPSession(id: id, cockpit: mac, policy: { SafetyPolicy() }, refusals: refusals,
                   hooks: .init(authorize: { let w = await self.welcome($0); await letIn(); return w }, status: { _ in },
                                begin: { await self.begin($0) }, end: { await self.end() }, mayLetGo: { await self.mayLetGo($0) }))
    }
    private func begin(_ c: Requester) async -> Bool {
        let ok = await timer.begin(c)
        await whileBeginning?()
        return ok
    }
    private func end() async {
        timer.end()
        let now = whileEnding; whileEnding = nil
        await now?()
    }
    private func welcome(_ c: Requester) async -> MCPSession.Welcome {
        let now = whileAsking; whileAsking = nil
        return await timer.admit(unless: { false }, ask: { asked += 1; await now?(); return true }, take: { guest = c }) == true ? .allowed : .busy
    }
    private func mayLetGo(_ c: Requester) -> Bool { guest == nil || guest == c }

    /// Lets the countdown reach its end, if it still runs.
    func deadline() async {
        clock.set(due: true)
        await timer.countdown?.value
        clock.set(due: false)
    }
    /// The person presses Stop. The session hears of it a moment later.
    func pressStop() {
        if let guest { refusals.add(Refusal(requester: guest)) }
        guest = nil
        mac.stopWatching()
        timer.stop(after: .seconds(20))
    }
    func stop(_ s: MCPSession) async { pressStop(); await s.stop() }
}

@Suite @MainActor struct Watching {
    private struct Reply { var failed: Bool, pictures: Int, text: String }
    private func call(_ s: MCPSession, _ name: String, _ args: JSONValue = [:]) async throws -> Reply {
        let line: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": args]]
        let r = try #require(await s.handle(String(decoding: try line.encoded(), as: UTF8.self))?["result"])
        let content = r["content"]?.array ?? []
        return Reply(failed: r["isError"] == true, pictures: content.filter { $0["type"] == "image" }.count, text: content.first?["text"]?.string ?? "")
    }
    private func act(_ s: MCPSession, _ steps: JSONValue...) async throws -> Reply { try await call(s, "act", ["steps": .array(steps)]) }
    /// The picture is from before the watch ended, so nothing is done and a new one comes back.
    private func refusedOnce(_ s: MCPSession, _ desk: Desk, _ steps: JSONValue...) async throws {
        let before = desk.mac.log
        let r = try await call(s, "act", ["steps": .array(steps)])
        #expect(r.failed && r.pictures == 1 && r.text.contains(BatchRunner.oldPicture) && !r.text.contains(BatchRunner.personTookOver))
        #expect(desk.mac.log.dropFirst(before.count).filter { $0 != "release" } == ["look settled"])
    }
    private static let key: JSONValue = ["action": "key", "text": "a"], click: JSONValue = ["action": "left_click", "coordinate": [1, 1]]
    private static let zoom: JSONValue = ["action": "zoom", "region": [1, 1, 10, 10]], open: JSONValue = ["action": "open", "target": "Notes"]
    private static let type: JSONValue = ["action": "type", "text": "hi"]

    // MARK: The timer

    @Test(arguments: [true, false]) func theWatchNeverStopsDuringACall(_ takesOver: Bool) async throws {
        let desk = Desk(), mac = desk.mac, s = desk.session()
        _ = try await call(s, "look")
        mac.onReview = {
            await desk.deadline()  // thirty seconds after the look, in the middle of the first check
            if takesOver { mac.touch() }
        }
        let r = try await act(s, Self.key)
        #expect(r.failed == takesOver && r.text.contains(BatchRunner.personTookOver) == takesOver)
        #expect(mac.log.contains("key:Ax1") != takesOver)
        #expect(mac.unwatched.isEmpty && desk.log == ["start", "pause", "start", "pause"])
    }

    @Test(arguments: ["key", "click", "type", "open"]) func takingOverIsNoticedAfterARest(_ step: String) async throws {
        let desk = Desk(), mac = desk.mac, s = desk.session()
        _ = try await call(s, "look")
        await desk.deadline()
        #expect(!mac.isWatching && desk.clock.asked == [.seconds(30)])
        try await refusedOnce(s, desk, Self.click)
        mac.onZoom = { mac.touch() }
        let r = try await act(s, Self.zoom, ["key": Self.key, "click": Self.click, "type": Self.type, "open": Self.open][step]!)
        #expect(r.failed && r.text.hasPrefix("1. zoom: OK\n2. ") && r.text.contains(BatchRunner.personTookOver))
        #expect(mac.log.filter { $0 != "release" } == ["look", "look settled", "zoom", "look settled"])
    }

    @Test func worksAgainAfterARest() async throws {
        let desk = Desk(), mac = desk.mac, s = desk.session()
        _ = try await call(s, "look")
        await desk.deadline()
        try await refusedOnce(s, desk, Self.zoom, Self.open, Self.click, Self.type, Self.key)
        let r = try await act(s, Self.zoom, Self.open, Self.click, Self.type, Self.key)
        #expect(!r.failed && r.pictures == 2)
        #expect(mac.log.filter { $0 != "release" } == ["look", "look settled", "zoom", "open:Notes", "leftx1@1,1", "type:hi", "key:Ax1", "look settled"] && mac.unwatched.isEmpty)
        #expect(desk.log == ["start", "pause", "stop", "stopped", "start", "pause", "start", "pause"])
        await desk.deadline()
        #expect(!mac.isWatching)
    }

    enum Meanwhile: CaseIterable, Sendable { case nothing, anotherRest, stop }
    @Test(arguments: Meanwhile.allCases) func aRestThatHasBegunEndsBeforeTheNextCall(_ meanwhile: Meanwhile) async throws {
        let desk = Desk(), s = desk.session()
        _ = try await call(s, "look")
        var finish: CheckedContinuation<Void, Never>?
        desk.whileStopping = {
            desk.whileStopping = nil  // a second stop must show up as a failure, not wait for ever
            await withCheckedContinuation { finish = $0 }  // like the camera, it can't be cut short
        }
        let rest = Task { await desk.deadline() }
        for _ in 0..<10_000 where finish == nil { await Task.yield() }
        try #require(finish != nil, "No rest began")
        if meanwhile == .anotherRest { desk.timer.stop(after: .seconds(60)) }  // the person opens the panel
        let reply = Task { try await call(s, "look") }
        for _ in 0..<10_000 where !desk.timer.isInUse { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        #expect(desk.log.last == "stop" && desk.mac.pictures == 1)
        if meanwhile == .stop { desk.pressStop() }
        finish?.resume()
        await rest.value
        let stopped = meanwhile == .stop
        #expect(try await reply.value.failed == stopped && desk.mac.pictures == (stopped ? 1 : 2))
        #expect(desk.log == ["start", "pause", "stop", "stopped"] + (stopped ? [] : ["start", "pause"]) && desk.mac.unwatched.isEmpty)
    }

    /// The same app can be connected twice.
    @Test func oneCallAtATime() async {
        let desk = Desk(), one = Requester(id: "1", name: "One")
        desk.guest = one
        #expect(await desk.timer.begin(one))
        #expect(await !desk.timer.begin(one))
        await desk.deadline()
        #expect(desk.timer.isInUse && desk.log == ["start"])
        desk.timer.end()
        #expect(await desk.timer.begin(one))
        desk.timer.end()
        await desk.deadline()
        #expect(!desk.timer.isInUse && desk.log == ["start", "pause", "start", "pause", "stop", "stopped"])
    }

    /// Their own request starts only when a connected app's call is over, and a rest that has begun too.
    @Test(arguments: [true, false]) func whoeverIsNextWaits(_ forACall: Bool) async {
        let desk = Desk(), one = Requester(id: "1", name: "One")
        var isFree = false, finish: CheckedContinuation<Void, Never>?
        await desk.timer.untilFree()  // nothing to wait for
        desk.guest = one
        #expect(await desk.timer.begin(one))
        if !forACall {
            desk.timer.end()
            desk.whileStopping = { desk.whileStopping = nil; await withCheckedContinuation { finish = $0 } }
            let rest = Task { await desk.deadline() }
            for _ in 0..<10_000 where finish == nil { await Task.yield() }
            desk.timer.keepOn()
            _ = rest
        }
        desk.guest = nil
        let next = Task { await desk.timer.untilFree(); isFree = true }
        for _ in 0..<50 { await Task.yield() }
        #expect(!isFree)
        if forACall { desk.timer.end() } else { finish?.resume() }
        await next.value
        #expect(isFree)
    }

    @Test func theEndOfWatchingCountsAsTakingOver() async throws {
        let mac = FakeMac(), (items, feed) = AsyncStream<BatchItem>.makeStream()
        mac.onReview = { mac.stopWatching() }
        feed.yield(.call(ToolCall(id: "1", name: "key", toolset: "computer", input: ["text": "a"])))
        feed.finish()
        let r = BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: try await mac.snapshot(settled: false))
        #expect(await r.run(items).first?.personTookOver == true && mac.unwatched.isEmpty && !mac.log.contains("key:Ax1"))
    }

    enum Gap: CaseIterable, Sendable { case none, before, before2, during, after, afterAndOnAgain }
    /// The app's own requests come here too. A picture is only good while the watch it was taken under lasts.
    @Test(arguments: Gap.allCases) func aPictureFromBeforeALapseIsNotUsed(_ gap: Gap) async throws {
        let mac = FakeMac(), (items, feed) = AsyncStream<BatchItem>.makeStream()
        if gap == .before || gap == .before2 { mac.stopWatching() }
        if gap == .before2 { mac.watch() }
        if gap == .during { mac.onSettledPicture = { mac.stopWatching(); mac.watch() } }
        let seen = try await mac.snapshot(settled: true)
        if gap == .after || gap == .afterAndOnAgain { mac.stopWatching() }
        if gap == .afterAndOnAgain { mac.watch() }
        let input: [(String, String?, JSONValue)] = [("zoom", "computer", ["region": [1, 1, 10, 10]]), ("open", nil, ["target": "Notes"]),
                                                     ("left_click", "computer", ["coordinate": [1, 1]]), ("type", "computer", ["text": "hi"])]
        for (i, (name, set, args)) in input.enumerated() { feed.yield(.call(ToolCall(id: "\(i)", name: name, toolset: set, input: args))) }
        feed.finish()
        let o = await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: seen).run(items)
        let good = gap == .none || gap == .before2
        #expect(o.count == 4 && o.allSatisfy { $0.isError != good && !$0.personTookOver && (good || $0.text == BatchRunner.oldPicture) })
        #expect(mac.log.filter { $0 != "release" } == ["look settled"] + (good ? ["zoom", "open:Notes", "leftx1@1,1", "type:hi"] : []) && mac.unwatched.isEmpty)
    }

    // MARK: Who may act, and when a call is over

    enum Ending: CaseIterable, Sendable { case look, failedLook, refusedFirstAct, act, failedStep, failedPicture, stopped }
    @Test(arguments: Ending.allCases) func everyApprovedCallBeginsAndEndsOnce(_ ending: Ending) async throws {
        let mac = FakeMac(), seen = Events()
        let s = MCPSession(id: "1", cockpit: mac, policy: { SafetyPolicy() }, hooks: .init(
            authorize: { _ in .allowed }, status: { _ in }, begin: { _ in seen.add(.say("begin")); return true }, end: { seen.add(.say("end")) }))
        let isLook = ending == .look || ending == .failedLook
        if !isLook, ending != .refusedFirstAct { _ = try await call(s, "look") }
        let before = seen.all.count
        if ending == .failedStep { mac.failOn = "leftx1@1,1" }
        if [.failedLook, .failedPicture].contains(ending) { mac.onSettledPicture = { throw ActionError.failed("No picture") } }
        if ending == .stopped { mac.onPerform = { [unowned s] _ in await s.stop() } }
        let r = isLook ? try await call(s, "look", ending == .failedLook ? ["display": 1] : [:]) : try await act(s, Self.click)
        #expect(r.failed == (ending != .look && ending != .act))
        #expect(Array(seen.all.dropFirst(before)) == [.say("begin"), .say("end")])
    }

    @Test func aCallThatIsTurnedAwayNeverBegins() async throws {
        for (welcome, taken) in [(MCPSession.Welcome.busy, false), (.refused, false), (.allowed, true)] {
            let mac = FakeMac(), seen = Events()
            let s = MCPSession(id: "1", cockpit: mac, policy: { SafetyPolicy() }, hooks: .init(authorize: { _ in welcome }, status: { _ in },
                begin: { _ in seen.add(.say("begin")); return true }, end: { seen.add(.say("end")) }, isTaken: { taken }))
            #expect(try await call(s, "look").failed && seen.all.isEmpty && mac.log.isEmpty)
        }
    }

    /// "Waiting for you" is also what the person reads while a question is open.
    @Test func aNameCannotEndACall() async throws {
        let desk = Desk(), mac = desk.mac, s = desk.session()
        _ = await s.handle(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"you"}}}"#)
        _ = try await call(s, "look")
        mac.onApprove = { await desk.deadline() }
        let r = try await act(s, ["action": "ask_person", "question": "Ready?"], Self.key)
        #expect(!r.failed && mac.log.contains("key:Ax1") && mac.unwatched.isEmpty)
        #expect(desk.log == ["start", "pause", "start", "pause"])
    }

    /// After a rest another app can be asked about, while the one let in before may still call.
    @Test(arguments: [false, true]) func lettingInTheNextAppWaitsForACall(_ takesOver: Bool) async throws {
        let desk = Desk(), mac = desk.mac, a = desk.session("a"), b = desk.session("b")
        _ = try await call(a, "look")
        await desk.deadline()
        try await refusedOnce(a, desk, Self.key)  // a new picture
        await desk.deadline()
        _ = try await call(a, "look")
        var finish: CheckedContinuation<Void, Never>?, acting: Task<Reply, any Error>?
        mac.onReview = { @MainActor in await withCheckedContinuation { finish = $0 }; if takesOver { mac.touch() } }
        desk.whileAsking = {
            acting = Task { try await act(a, Self.key) }
            for _ in 0..<10_000 where finish == nil { await Task.yield() }
        }
        let before = mac.log.count
        let turned = try await call(b, "look")  // the person says yes while the first one is at work
        try #require(finish != nil, "No call began")
        #expect(turned.failed && turned.pictures == 0 && turned.text.contains("in use") && desk.guest?.id == "a" && desk.timer.isInUse)
        #expect(mac.log.count == before)
        finish?.resume()
        let r = try await #require(acting).value
        #expect(r.failed == takesOver && r.text.contains(BatchRunner.personTookOver) == takesOver && mac.log.contains("key:Ax1") != takesOver)
        #expect(try await !call(b, "look").failed && desk.guest?.id == "b" && mac.unwatched.isEmpty)
        #expect(desk.log.suffix(4) == ["start", "pause", "start", "pause"])
    }

    /// A client that goes away or is stopped lets go of what it held, not of what the next one holds.
    @Test func onlyWhoeverHasTheMacLetsGo() async throws {
        let desk = Desk(), a = desk.session("a"), b = desk.session("b")
        _ = try await call(a, "look")
        await a.stop()
        #expect(desk.mac.log == ["look", "release"])
        desk.guest = nil
        await a.stop()  // nobody has it
        #expect(desk.mac.log == ["look", "release", "release"])
        _ = try await call(b, "look")
        #expect(try await !act(b, ["action": "left_mouse_down"]).failed)
        let before = desk.mac.log
        await a.stop()
        #expect(desk.mac.log == before && desk.timer.countdown?.isCancelled == false)
        await b.stop()
        #expect(desk.mac.log == before + ["release"])
    }

    @Test func onlyTheAppLetInLastMayAct() async throws {
        let desk = Desk(), a = desk.session("a"), b = desk.session("b")
        _ = try await call(a, "look")
        _ = try await call(b, "look")
        let before = (desk.mac.log, desk.log, desk.timer.countdown)
        #expect(try await act(a, Self.click).failed && desk.mac.log == before.0)
        // Nor does it start the other one's countdown afresh, or a client that keeps trying could keep the watch on.
        #expect(desk.log == before.1 && desk.timer.countdown == before.2 && before.2?.isCancelled == false)
        await desk.deadline()
        #expect(!desk.mac.isWatching)  // turning one away does not keep the watch on for the other
        #expect(try await act(a, Self.click).text.contains("Call look first") && desk.asked == 3)
        #expect(!desk.mac.log.contains("leftx1@1,1"))
    }

    // MARK: Stop

    enum Moment: CaseIterable, Sendable { case beingLetIn, beginning, switchingDisplay, waitingForHands, takingThePicture, step, finalPicture, endingALook, endingAnAct, betweenCalls }
    @Test(arguments: Moment.allCases) func nothingIsSeenDoneOrKeptAfterStop(_ moment: Moment) async throws {
        let desk = Desk(), mac = desk.mac, box = Box()
        let s = desk.session(letIn: { if let s = box.take() { await desk.stop(s) } })
        let stop: @Sendable () async -> Void = { [unowned s] in await desk.stop(s) }
        if ![.beingLetIn, .switchingDisplay, .waitingForHands, .takingThePicture, .endingALook].contains(moment) { _ = try await call(s, "look") }
        let before = mac.log.count
        var r: Reply
        switch moment {
        case .beingLetIn: box.put(s); r = try await call(s, "look")
        case .beginning: desk.whileBeginning = { await desk.stop(s) }; r = try await act(s, Self.click)
        case .switchingDisplay: mac.onSwitch = stop; r = try await call(s, "look", ["display": 1])
        case .waitingForHands: mac.onWaitForHandsOff = stop; r = try await call(s, "look")
        case .takingThePicture: mac.onSettledPicture = stop; r = try await call(s, "look", ["display": 1])
        case .step: mac.onPerform = { _ in await stop() }; r = try await act(s, Self.click, Self.key)
        case .finalPicture: mac.onSettledPicture = stop; r = try await act(s, Self.click)
        case .endingALook: desk.whileEnding = { await desk.stop(s) }; r = try await call(s, "look")
        case .endingAnAct: desk.whileEnding = { await desk.stop(s) }; r = try await act(s, Self.click)
        case .betweenCalls: desk.pressStop(); r = try await act(s, Self.click)  // the session has not heard of it yet
        }
        #expect(r.failed && r.pictures == 0 && !mac.isWatching)  // nor is the person watched again for a picture nobody gets
        let done: [String] = switch moment {
        case .beingLetIn, .beginning, .waitingForHands, .betweenCalls: []
        case .switchingDisplay: ["display:1"]
        case .takingThePicture: ["display:1", "look settled"]
        case .endingALook: ["look"]
        case .step: ["leftx1@1,1"]
        case .finalPicture, .endingAnAct: ["leftx1@1,1", "look settled"]
        }
        if moment == .endingALook { #expect(r.text.hasPrefix("Stopped by the person")) }
        if moment == .endingAnAct { #expect(r.text.hasPrefix("1. left_click: OK\nStopped by the person")) }  // it was done, so it is told
        #expect(mac.log.dropFirst(before).filter { $0 != "release" } == done)
        mac.onSwitch = nil
        (mac.onWaitForHandsOff, mac.onSettledPicture, mac.onPerform, desk.whileBeginning) = (nil, nil, nil, nil)

        // Not even asked again until the person allows it, and then the old picture is gone.
        let (asked, after) = (desk.asked, mac.log.filter { $0 != "release" })
        #expect(try await act(s, Self.click).text.contains("The person stopped this client") && desk.asked == asked)
        desk.refusals.lift(Refusal(requester: Requester(id: "1", name: "")))
        #expect(try await act(s, Self.click).text.contains("Call look first") && desk.asked == asked + 1)
        #expect(mac.log.filter { $0 != "release" } == after)
    }

    /// The app looks at who was let in too, but it must not be the only one to notice. Being let in does not outlive a Stop.
    @Test func stopWhileBeingLetInIsNotForgotten() async throws {
        let mac = FakeMac(), box = Box(), seen = Events()
        let s = MCPSession(id: "1", cockpit: mac, policy: { SafetyPolicy() }, hooks: .init(
            authorize: { _ in seen.add(.say("ask")); if let s = box.take() { await s.stop() }; return .allowed },
            status: { _ in }, begin: { _ in true }, end: {}))
        box.put(s)
        #expect(try await call(s, "look").failed && !mac.log.contains("look"))
        #expect(try await !call(s, "look").failed && seen.all == [.say("ask"), .say("ask")])
    }

    @Test func stopDuringACallStillEndsTheWatch() async throws {
        let desk = Desk(), mac = desk.mac, s = desk.session()
        _ = try await call(s, "look")
        mac.onPerform = { [unowned s] _ in
            await desk.stop(s)
            await desk.deadline()  // must wait for the call
            mac.watch()            // a step that was under way can switch it back on
        }
        _ = try await act(s, Self.click)
        #expect(mac.isWatching && !desk.log.contains("stop"))
        await desk.deadline()
        #expect(!mac.isWatching && desk.clock.asked.last == .seconds(20))
    }

    @Test func theirOwnRequestKeepsTheWatch() async throws {
        let desk = Desk(), mac = desk.mac, s = desk.session()
        _ = try await call(s, "look")
        mac.onPerform = { [unowned s] _ in
            await MainActor.run { desk.guest = nil; desk.timer.keepOn() }
            await s.stop()
        }
        _ = try await act(s, Self.click)
        await desk.deadline()
        #expect(mac.isWatching && desk.log == ["start", "pause", "start"])
    }

    @Test(arguments: [true, false]) func aFailedLookDropsTheOlderPicture(_ noSuchDisplay: Bool) async throws {
        let desk = Desk(), s = desk.session()
        _ = try await call(s, "look")
        if noSuchDisplay { desk.mac.onSwitch = { throw ActionError.invalid("There is no display 1") } }
        else { desk.mac.onSettledPicture = { throw ActionError.failed("No picture") } }
        #expect(try await call(s, "look", ["display": 1]).failed)
        #expect(try await act(s, Self.click).text.contains("Call look first") && !desk.mac.log.contains("leftx1@1,1"))
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var session: MCPSession?
    func put(_ s: MCPSession) { lock.withLock { session = s } }
    func take() -> MCPSession? { lock.withLock { defer { session = nil }; return session } }
}
