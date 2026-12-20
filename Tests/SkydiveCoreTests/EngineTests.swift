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
    let snap = Snapshot(jpeg: Data(), mapper: DisplayMapper(image: Size(1000, 600), display: Rect(0, 0, 2000, 1200)), watch: 0)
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
    private func patiently(_ mac: FakeMac, _ items: [BatchItem], patience: Duration = .seconds(5), refusals: Refusals = Refusals(),
                           requester: Requester = .person) async -> [ToolOutcome] {
        let (s, c) = AsyncStream<BatchItem>.makeStream()
        items.forEach { c.yield($0) }
        c.finish()
        return await BatchRunner(cockpit: mac, policy: SafetyPolicy(), snapshot: snap, patience: patience, refusals: refusals, requester: requester).run(s)
    }
    private let spotify = TargetInfo(appName: "Spotify", bundleID: "com.spotify.client", role: "AXButton", label: "Search")
    private let panel = TargetInfo(appName: "Claude Skydive", bundleID: "dev.claudeskydive.app", role: "AXWindow")
    private let notes = TargetInfo(appName: "Notes", bundleID: "com.apple.Notes")
    private var click: ToolCall { call("1", "left_click", ["coordinate": [500, 40]]) }

    @Test func firstCoveredClickYieldsBeforeCheckingFocus() async {
        let mac = FakeMac()
        mac.info = panel
        mac.front = spotify
        mac.panelHasKeyboard = true
        mac.onMovePanel = { m in
            guard !m.panelHasKeyboard else { return false }
            m.note("move")
            m.info = m.front!
            return true
        }
        mac.onAim = { $0.note("aim") }
        let result = await run(mac, [click])
        #expect(!result[0].isError && mac.log == ["yield", "move", "aim", "leftx1@500,40"])
    }

    @Test(arguments: ["key", "hold_key", "type"])
    func approvedKeyboardInputRechecksFocus(_ name: String) async {
        let original = TargetInfo(appName: "Messages", bundleID: "com.apple.MobileSMS", role: "AXTextField", processID: 3)
        var restarted = original, secure = original
        restarted.processID = 5
        secure.isSecure = true
        let step = call("1", name, ["text": name == "type" ? "Hi\n" : "Return", "duration": 1])
        for next in [original, restarted, notes, secure] {
            let mac = FakeMac()
            mac.infoFor = { [unowned mac] _ in mac.log.contains { $0.hasPrefix("ask:") } ? next : original }
            let result = await run(mac, [step, click])
            #expect(mac.log.first?.hasPrefix("ask:") == true)
            #expect(result[0].isError == (next != original))
            if next != original {
                #expect(result[1].text == BatchRunner.skippedAfterFailure)
                #expect(mac.log.dropFirst().allSatisfy { $0 == "release" })
            }
        }
    }

    @Test func changedReviewStopsUnapprovedReturn() async {
        let mac = FakeMac()
        let plain = TargetInfo(appName: "Notes", bundleID: notes.bundleID, role: "AXButton", label: "Bold", processID: 3)
        mac.infoFor = { [unowned mac] _ in
            var t = plain
            if !mac.log.isEmpty { t.label = "Delete" }
            mac.note("check")
            return t
        }
        let result = await run(mac, [call("1", "key", ["text": "Return"])])
        #expect(result[0].isError && !mac.log.contains { $0.hasPrefix("key:") })
    }

    @Test func keyboardRefusalDistinguishesOurPanelFromBlockedApps() async {
        for name in ["key", "hold_key", "type"] {
            let step = call("1", name, ["text": "a", "duration": 1])
            let mac = FakeMac()
            mac.info = panel
            let own = await run(mac, [step])
            #expect(own[0].isError && own[0].text.contains("Claude Skydive") && !own[0].text.contains("blocked list"))
            mac.info = TargetInfo(appName: "Passwords", bundleID: "com.apple.Passwords")
            let blocked = await run(mac, [step])
            #expect(blocked[0].text == "Passwords has keyboard focus and is on the blocked list. Check which app is in front.")
            #expect(mac.log.allSatisfy { $0 == "release" })
        }
    }

    @Test func takeoverDuringLookupStopsChunkAndFinalDispatch() async {
        for stream in [true, false] {
            let mac = FakeMac()
            mac.infoFor = { [unowned mac] _ in
                if stream || !mac.log.isEmpty { mac.touch() }
                mac.note("check")
                return mac.info
            }
            var items: [BatchItem] = stream ? [.typing(id: "1", "Hi")] : []
            items += [.call(call("1", "type", ["text": "Hi"])), .call(call("2", "type", ["text": "later"]))]
            let result = await patiently(mac, items)
            #expect(result.map(\.text) == [BatchRunner.personTookOver, BatchRunner.personTookOver])
            #expect(mac.log.filter { $0 != "release" } == (stream ? ["check"] : ["check", "check"]))
        }
    }

    @Test func failedChunkStopsWithoutReplay() async {
        for failing in ["Hel", "lo"] {
            let mac = FakeMac()
            mac.failOn = "type:" + failing
            let result = await patiently(mac, [.typing(id: "1", "Hel"), .typing(id: "1", "lo"), .typing(id: "1", "!"),
                                               .call(call("1", "type", ["text": "Hello!"])), .call(call("2", "type", ["text": "later"]))])
            #expect(result.map(\.isError) == [true, true])
            #expect(mac.log.filter { $0 != "release" } == (failing == "Hel" ? ["type:Hel"] : ["type:Hel", "type:lo"]))
            #expect(result[0].text.contains("Typing failed.") && result[0].text.contains("typed"))
            #expect(!result[1].text.contains("typed"))
        }
    }

    @Test func stoppedStreamReportsPartialOrCompleteTyping() async {
        for full in ["Hello", "Hello you"] {
            let mac = FakeMac()
            mac.onPerform = { [unowned mac] _ in mac.info = spotify }
            let result = await patiently(mac, [.typing(id: "1", "Hello"), .call(call("1", "type", ["text": .string(full)])), .call(call("2", "type", ["text": "later"]))])
            let why = result[0].text
            #expect(result.map(\.isError) == [true, true] && mac.log.filter { $0 != "release" } == ["type:Hello"])
            #expect(why.contains("already typed") && why.contains("repeat") && why.contains("new picture"))
            #expect(why.contains(full == "Hello" ? "All the text" : "Some text"))
            #expect(!why.contains("Hello") && !result[1].text.contains("typed"))
        }
    }

    @Test func panelReasonSurvivesKeyboardRechecks() async {
        let blocked = TargetInfo.stoppedByPanel("A question is open.")
        for stream in [true, false] {
            let mac = FakeMac()
            mac.infoFor = { [unowned mac] _ in
                defer { mac.note("check") }
                return mac.log.isEmpty ? mac.info : blocked
            }
            var items: [BatchItem] = stream ? [.typing(id: "1", "Hi")] : []
            items += [.call(call("1", "type", ["text": "Hi!"])), .call(call("2", "type", ["text": "later"]))]
            let result = await patiently(mac, items)
            #expect(result[0].isError && result[0].text.contains("A question is open."))
            #expect(result[0].text.contains("already typed") == stream)
            #expect(mac.log.filter { $0 != "check" && $0 != "release" } == (stream ? ["type:Hi"] : []))
        }
    }

    @Test(arguments: [true, false])
    func streamedChunksAndRemainderStayInOneProcess(_ secondChunk: Bool) async {
        let first = TargetInfo(appName: "Notes", bundleID: notes.bundleID, role: "AXTextArea", processID: 3)
        var restarted = first, secure = first
        restarted.processID = 4
        secure.isSecure = true
        for next in [spotify, restarted, secure] {
            let mac = FakeMac()
            mac.info = first
            mac.onPerform = { [unowned mac] _ in mac.info = next }
            var items: [BatchItem] = [.typing(id: "1", "Hel")]
            if secondChunk { items.append(.typing(id: "1", "lo ")) }
            items += [.call(call("1", "type", ["text": "Hello you"])), .call(call("2", "type", ["text": "later"]))]
            let result = await patiently(mac, items)
            #expect(result.map(\.isError) == [true, true])
            #expect(mac.log.filter { $0 != "release" } == ["type:Hel"])
            #expect(result[0].text.contains("already typed") && result[0].text.contains("repeat"))
        }
    }

    @Test func approvedClickRequiresTheSameControl() async {
        let send = TargetInfo(appName: "Mail", bundleID: "com.example.mail", role: "AXButton", label: "Send", processID: 3)
        var ordinary = send, otherRole = send, restarted = send
        ordinary.label = "Bold"; otherRole.role = "AXLink"; restarted.processID = 4
        for next in [ordinary, otherRole, restarted] {
            let mac = FakeMac()
            mac.info = send
            mac.onAim = { $0.info = next }
            let result = await run(mac, [click])
            #expect(result[0].isError && mac.log == ["ask:Click “Send” in Mail?", "release", "release"])
        }
    }

    @Test(arguments: ["left_click", "key", "hold_key", "type", "scroll", "read_controls", "drag source", "drag destination"])
    func grantStopsTheStepAndBatch(_ kind: String) async {
        let mac = FakeMac()
        mac.info = spotify
        mac.info.needsAccess = true
        mac.accessAfter = 1
        let step: ToolCall
        switch kind {
        case "read_controls":
            step = ToolCall(id: "1", name: kind, input: [:])
            mac.afterAccess = TargetInfo(appName: "Claude", bundleID: "com.anthropic.claudefordesktop")
        case "key", "hold_key":
            step = call("1", kind, ["text": "cmd+f", "duration": 1])
            mac.afterAccess = notes
        case "type": step = call("1", kind, ["text": "song"])
        case "scroll": step = call("1", kind, ["scroll_direction": "down", "coordinate": [20, 20]])
        case "drag source", "drag destination":
            step = call("1", "left_click_drag", ["start_coordinate": [1, 1], "coordinate": [50, 50]])
            if kind == "drag destination" {
                mac.info = TargetInfo(appName: "Notes", bundleID: notes.bundleID, needsAccess: true)
                mac.afterAccess = spotify
            }
        default:
            step = click
            mac.afterAccess = TargetInfo(appName: "Spotify", bundleID: spotify.bundleID, role: "AXButton", label: "Play")
        }
        mac.onAim = { $0.note("aim") }
        let app = mac.info.appName
        var items: [BatchItem] = kind == "type" ? [.typing(id: "1", "so")] : []
        items += [.call(step), .typing(id: "2", "more"), .call(call("2", "type", ["text": "more"]))]
        let result = await patiently(mac, items)
        #expect(result[0].isError && result[0].text.contains("allowed " + app) && result[0].text.contains("new picture"))
        #expect(result[1].text == BatchRunner.skippedAfterFailure)
        #expect(mac.log == ["macOS asks:" + app, "done asking", "release", "release"])
    }
    @Test func coveredClickResolvesAndReviewsTheExposedControl() async {
        for label in ["Search", "Delete"] {
            let mac = FakeMac()
            mac.front = spotify
            mac.info = panel
            mac.answer = false
            mac.onMovePanel = { mac in
                mac.note("moved panel")
                mac.info = mac.front!
                mac.info.role = "AXButton"
                mac.info.label = label
                return true
            }
            let result = await run(mac, [click])
            #expect(mac.log.first == "moved panel")
            #expect(result[0].isError == (label == "Delete"))
            #expect(mac.log.contains("leftx1@500,40") == (label == "Search"))
            #expect(mac.log.contains("ask:Click “Delete” in Spotify?") == (label == "Delete"))
        }
    }
    @Test func coveredClickFailsClosed() async {
        for exposed in [nil, panel, TargetInfo(), notes, TargetInfo(bundleID: spotify.bundleID), TargetInfo(bundleID: "com.apple.Passwords"),
                        TargetInfo(bundleID: "com.apple.accessibility.universalAccessAuthWarn", needsAccess: true)] {
            let mac = FakeMac()
            mac.front = spotify
            mac.info = panel
            mac.onMovePanel = { mac in
                guard let exposed else { return false }
                mac.info = exposed
                return true
            }
            let result = await run(mac, [click, click])
            #expect(result[0].isError && result[1].text == BatchRunner.skippedAfterFailure)
            #expect(result[0].text.contains("panel") && !result[0].text.contains("blocked list"))
            #expect(mac.log == ["release", "release"])
        }
    }
    @Test func exposedAppStillNeedsPermissionAndAFreshPicture() async {
        let mac = FakeMac()
        mac.info = panel
        mac.front = spotify
        mac.onMovePanel = { mac in
            mac.info = mac.front!
            mac.info.needsAccess = true
            return true
        }
        let result = await run(mac, [click, click])
        #expect(result[0].isError && result[0].text.contains("allowed Spotify"))
        #expect(result[1].text == BatchRunner.skippedAfterFailure)
        #expect(mac.log == ["macOS asks:Spotify", "done asking", "release", "release"])
    }
    @Test func protectedFocusAndMissingTargetsDoNotTriggerPermissionRequests() async {
        let mac = FakeMac()
        mac.info = TargetInfo(appName: "Claude", bundleID: "com.anthropic.claudefordesktop", needsAccess: true)
        let key = await run(mac, [call("1", "key", ["text": "cmd+f"])])
        #expect(key[0].isError && key[0].text.contains("Claude has keyboard focus"))
        let read = await run(mac, [ToolCall(id: "1", name: "read_controls", input: [:])])
        #expect(read[0].isError && read[0].text.contains("front app"))
        mac.info = TargetInfo(needsAccess: true)
        let lost = await run(mac, [click])
        #expect(lost[0].isError && lost[0].text.contains("identify the target"))
        #expect(mac.log.allSatisfy { $0 == "release" })
    }
    @Test func coveredClickChecksFocusAndHitAgainBeforePressing() async {
        for focusChanged in [true, false] {
            let mac = FakeMac()
            mac.front = spotify
            mac.info = panel
            mac.onMovePanel = { mac in mac.note("moved panel"); mac.info = mac.front!; return true }
            let other = notes, own = panel
            mac.onAim = { mac in
                if focusChanged { mac.front = other } else { mac.info = own }
            }
            let result = await run(mac, [click])
            #expect(result[0].isError && mac.log == ["moved panel", "release", "release"])
        }
    }
    @Test func looksAtTheControlAgainOnceLetIn() async {
        let mac = locked(after: 1)
        mac.info.label = "Send"
        mac.answer = false
        let first = await run(mac, [click])
        #expect(first[0].isError && mac.log == ["macOS asks:Mail", "done asking", "release", "release"])
        let retry = await run(mac, [click])
        #expect(retry[0].isError && mac.log.contains("ask:Click “Send” in Mail?") && !mac.log.contains("leftx1@500,40"))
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
    @Test func notNowIsANo() async {
        let mac = locked(after: 1), began = ContinuousClock.now
        mac.saysNotNow = true
        let o = await patiently(mac, [.call(call("1", "left_click", ["coordinate": [1, 1]])), .call(call("2", "left_click", ["coordinate": [2, 2]]))])
        #expect(o[0].isError && o[0].text.contains("did not allow Claude Skydive to control Mail") && o[1].isError)
        #expect(mac.log.prefix(2) == ["macOS asks:Mail", "done asking"] && !mac.log.contains { $0.hasPrefix("left") })
        #expect(ContinuousClock.now - began < .seconds(2))  // no waiting once they have answered
    }
    @Test func looksAgainBetweenMovingAndPressing() async {
        let click = BatchItem.call(call("1", "left_click", ["coordinate": [1, 1]]))
        let drag = BatchItem.call(call("1", "left_click_drag", ["start_coordinate": [1, 1], "coordinate": [50, 50]]))
        let here = TargetInfo(appName: "Notes", bundleID: "com.apple.Notes", role: "AXButton", label: "Bold")
        // What can be under the pointer by the time it gets there.
        var other = here, locked = here, secret = here, risky = here, blocked = here
        other.bundleID = "com.example.other"; locked.needsAccess = true; secret.isSecure = true; risky.label = "Delete"; blocked.bundleID = "com.apple.passwords"
        for item in [click, drag] {
            for (n, now) in [other, locked, secret, risky, blocked].enumerated() where !(n == 2 || n == 3) || item.isClick {
                let mac = FakeMac()
                mac.info = here
                mac.onAim = { $0.info = now }
                let o = await patiently(mac, [item, .call(call("2", "left_click", ["coordinate": [2, 2]]))])
                #expect(o[0].isError && o[0].text == BatchRunner.movedOn && o[1].isError, "\(now)")
                // Nothing pressed, dragged or asked: it only lets go, once for the failed step and once at the end of the batch.
                #expect(mac.log == ["release", "release"], "\(now)")
            }
            let mac = FakeMac()
            mac.info = here
            let o = await patiently(mac, [item])
            #expect(!o[0].isError && mac.log.count == 1)
        }
        // A yes to one button is not a yes to the one that took its place.
        for (then, presses) in [("Send", true), ("Delete", false)] {
            let mac = FakeMac()
            mac.info = here
            mac.info.label = "Send"
            mac.onAim = { $0.info.label = then }
            let o = await patiently(mac, [click])
            #expect(o[0].isError != presses && mac.log.contains("leftx1@1,1") == presses)
        }
    }
    @Test func aNoIsNotAskedAgain() async {
        let click = BatchItem.call(call("1", "left_click", ["coordinate": [1, 1]])), refusals = Refusals()
        let code = Requester(id: "100@1.5", name: "Claude Code"), twin = Requester(id: "200@1.7", name: "Claude Code")
        func tryIt(_ who: Requester, app: String = "com.example.mail", answer: Bool = false) async -> (ToolOutcome, asked: Bool) {
            let mac = locked(after: 0)
            mac.info.bundleID = app
            mac.saysNotNow = !answer
            let o = await patiently(mac, [click], refusals: refusals, requester: who)
            return (o[0], mac.log.contains("macOS asks:Mail"))
        }
        #expect(await tryIt(code).asked)
        for _ in 0..<8 {  // a client that keeps trying
            let again = await tryIt(code)
            #expect(!again.asked && again.0.isError && again.0.text.contains("Let It Ask Again"))
        }
        #expect(await tryIt(code, app: "com.example.other").asked)  // another app is another question
        let other = await tryIt(twin, answer: true)  // same name, someone else
        #expect(other.asked && other.0.isError && other.0.text.contains("allowed Mail"))
        #expect(await tryIt(.person, answer: true).asked)
        refusals.lift(Refusal(requester: code, app: TargetInfo(appName: "Mail", bundleID: "com.example.mail")))
        let lifted = await tryIt(code, answer: true)
        #expect(lifted.asked && lifted.0.isError && lifted.0.text.contains("allowed Mail"))
        #expect(!refusals.contains(Refusal(requester: code, app: TargetInfo(bundleID: "com.example.mail"))))
    }
    @Test func noAnswerIsNotAskedAgainEither() async {
        let click = BatchItem.call(call("1", "left_click", ["coordinate": [1, 1]])), refusals = Refusals(), who = Requester(id: "1", name: "X")
        for asked in [true, false] {
            let mac = locked(after: nil)
            let o = await patiently(mac, [click], patience: .milliseconds(200), refusals: refusals, requester: who)
            #expect(o[0].isError && mac.log.contains("macOS asks:Mail") == asked)
        }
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
        #expect(mac.log.contains("done asking"))  // or the card would stay on screen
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
    @Test func aWaitAfterAStepEndsWhenTheScreenHasComeToRest() async {
        let mac = FakeMac(), began = ContinuousClock.now
        mac.arrivesAfter = .milliseconds(150)
        let o = await run(mac, [call("1", "left_click", ["coordinate": [1, 1]]), call("2", "wait", ["duration": 5])])
        #expect(o.allSatisfy { !$0.isError } && o[1].text.contains("came to rest after 0.") && ContinuousClock.now - began < .seconds(2))
    }
    @Test func aWaitByItselfRunsInFull() async {
        let mac = FakeMac(), began = ContinuousClock.now
        mac.arrivesAfter = .zero
        let o = await run(mac, [call("1", "wait", ["duration": 0.4])])
        #expect(o[0].text == "OK" && ContinuousClock.now - began >= .milliseconds(400))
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
        #expect(o[2].text.contains("Button") && mac.log.prefix(5) == ["open:Notes", "draw:1", "outline", "display:2", "ask:OK?"])
    }
}

@Suite struct Flights {
    enum AfterStep: CaseIterable, Sendable { case pictureFailure, mixedOutcomes, stopInCapture, stopWaiting, imageAfterStop }

    @Test(arguments: AfterStep.allCases)
    func keepsToolResultsAcrossPictureInterruptions(_ mode: AfterStep) async throws {
        let mac = FakeMac(), events = Events()
        let fails = mode == .pictureFailure || mode == .mixedOutcomes
        var calls = [C.computer("a", "left_click", ["coordinate": [1, 1]])]
        if mode == .mixedOutcomes {
            mac.failOn = "leftx1@2,2"
            calls += [C.computer("b", "left_click", ["coordinate": [2, 2]]), C.computer("c", "key", ["text": "Return"])]
        }
        mac.onWaitForHandsOff = { [unowned mac] in
            guard mode == .stopWaiting, mac.log.contains("leftx1@1,1"), !mac.log.contains("paused") else { return }
            mac.note("paused")
            try? await Task.sleep(for: .seconds(3))
        }
        mac.onSettledPicture = { [unowned mac] in
            if fails { throw ActionError.failed("Picture failed.") }
            try Task.checkCancellation()
            mac.note("paused")
            do { try await Task.sleep(for: .seconds(3)) }
            catch { if mode != .imageAfterStop { throw error } }
        }
        let client = C([C.reply(calls), C.reply([C.text("Ready.")])])
        let f = Flight(client: client, cockpit: mac) { events.add($0) }
        await f.submit("Start")
        if !fails {
            let deadline = ContinuousClock.now + .seconds(2)
            while !mac.log.contains("paused") && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(mac.log.contains("paused"))
            await f.stop()
        }
        await f.waitUntilIdle()
        #expect(events.ending == (fails ? .failed("Picture failed.") : .stopped))
        #expect(client.requests.count == 1)
        await f.submit("Continue")
        await f.waitUntilIdle()
        try #require(client.requests.count == 2)
        checkHistories(client)
        let messages = try #require(client.requests[1].body["messages"]?.array)
        #expect(messages.last?["content"]?.array?.last?["text"] == "The person says: Continue")
        #expect(messages.last?["content"]?.array?.first?["type"] == "image")
        if mode == .stopWaiting { #expect(!mac.log.contains("look settled")) }
        #expect(mac.log.filter { $0.hasPrefix("left") || $0.hasPrefix("key:") } ==
                (mode == .mixedOutcomes ? ["leftx1@1,1", "leftx1@2,2"] : ["leftx1@1,1"]))
        try #require(messages.count == 4)
        let results = try #require(messages[2]["content"]?.array)
        #expect(results.compactMap { $0["tool_use_id"]?.string } == (mode == .mixedOutcomes ? ["a", "b", "c"] : ["a"]))
        #expect(results.map { $0["is_error"] == true } == (mode == .mixedOutcomes ? [false, true, true] : [false]))
        #expect(results.compactMap { $0["content"]?.array?.first?["text"]?.string } ==
                (mode == .mixedOutcomes ? ["OK", "It broke.", BatchRunner.skippedAfterFailure] : ["OK"]))
        let images = results.flatMap { $0["content"]?.array ?? [] }.filter { $0["type"] == "image" }
        #expect(images == (mode == .imageAfterStop ? [Flight.image(Data("jpeg2".utf8))] : []))
    }

    @Test(arguments: ["follow-up", "after another result", "disconnect", "disconnect after close", "truncated"])
    func warnsWhenTypingWouldBeMissingFromHistory(_ interruption: String) async throws {
        let steer = interruption == "follow-up" || interruption == "after another result"
        let closed = interruption == "disconnect after close"
        let mac = FakeMac(), events = Events()
        let (signal, resume) = AsyncStream<Void>.makeStream()
        // Bound a regression where the expected input never reaches the fake.
        let timeout = Task { try await Task.sleep(for: .seconds(3)); resume.finish() }
        defer { timeout.cancel() }
        let typing = C.computer("t", "type", ["text": "Hello"], pieces: 1)
        var stream = [C.start]
        if interruption == "after another result" { stream += C.events(C.computer("a", "screenshot", [:]), 0) }
        if closed {
            stream += C.events(typing, 1) + C.events(C.computer("b", "cursor_position", [:]), 2)
        } else {
            // Leave both the JSON and the tool block open. The first chunk has returned by the second.
            stream += C.events((typing.0, [["type": "input_json_delta", "partial_json": "{\"text\":\"Hel"],
                                          ["type": "input_json_delta", "partial_json": "lo"]]), 1).dropLast()
        }
        stream.append(.waitFor(signal))
        if interruption.hasPrefix("disconnect") { stream.append(.fail(.network("offline"))) }
        let client = C([stream, C.reply([C.text("Ready.")])])
        let f = Flight(client: client, cockpit: mac) { events.add($0) }
        mac.onPerform = { action in
            guard action == (closed ? "cursorPosition" : "type:lo") else { return }
            if steer { await f.submit("Change course") }
            resume.finish()
        }
        await f.submit("Start")
        await f.waitUntilIdle()
        if !steer {
            #expect(client.requests.count == 1 && mac.pictures == 1)
            if case .failed = events.ending {} else { Issue.record("Interrupted typing reported success") }
            await f.submit("Change course")
            await f.waitUntilIdle()
        }
        checkHistories(client)
        try #require(client.requests.count == 2)
        let last = try #require(client.requests[1].body["messages"]?.array?.last?["content"]?.array)
        let parts = last.flatMap { $0["content"]?.array ?? [$0] }
        #expect(parts.contains(Flight.image(Data("jpeg2".utf8))))
        #expect(last.compactMap { $0["tool_use_id"]?.string } == (interruption == "after another result" ? ["a"] : []))
        #expect(last.last?["text"] == "The person says: Change course")
        let notices = last.compactMap { $0["text"]?.string }.filter { $0.contains("typed") }
        #expect(notices.count == 1 && notices[0].contains("repeat") && notices[0].contains("new picture"))
        #expect(!notices.contains { $0.contains("Hel") || $0.contains("person says") })
        #expect(mac.log.filter { $0.hasPrefix("type:") } == (closed ? ["type:Hello"] : ["type:Hel", "type:lo"]))
        await f.submit("Next")
        await f.waitUntilIdle()
        let next = try #require(client.requests.last?.body["messages"]?.array?.last?["content"]?.array)
        #expect(!next.contains { $0["text"]?.string?.contains("typed") == true })
    }

    @Test func takeoverAfterTypingKeepsTheWarningAndFreshPicture() async throws {
        let mac = FakeMac()
        mac.onPerform = { [unowned mac] _ in mac.touch() }
        let typing = C.computer("a", "type", ["text": "Hello"], pieces: 1)
        let claude = FakeClaude([C.reply([typing]), C.reply([C.text("Stopped.")])])
        let (_, events) = await fly(claude, mac)
        let content = try #require(claude.requests.last?.body["messages"]?.array?.last?["content"]?.array)
        let why = try #require(content.first?["content"]?.array?.first?["text"]?.string)
        #expect(why.contains("already typed") && why.contains("repeat") && why.contains("mouse or keyboard"))
        #expect(content.first?["is_error"] == true && content.last?["type"] == "image")
        #expect(events.all.contains(.status("You’ve got the mouse")))
        #expect(mac.log.filter { $0.hasPrefix("type:") } == ["type:Hello"])
    }

    @Test func grantSendsANewPictureBeforeRetrying() async {
        let key = C.computer("a", "key", ["text": "cmd+f"])
        let mac = FakeMac()
        mac.info.needsAccess = true
        let claude = FakeClaude([C.reply([key, C.computer("b", "type", ["text": "stale"])]),
                                 C.reply([C.computer("c", "type", ["text": "fresh"])]), C.reply([C.text("Done.")])])
        _ = await fly(claude, mac)
        checkHistories(claude)
        let content = claude.requests[1].body["messages"]!.array!.last!["content"]!.array!
        #expect(content[0]["is_error"] == true && content[1]["is_error"] == true && content.last?["type"] == "image")
        #expect(mac.log.prefix(6) == ["look", "macOS asks:Notes", "done asking", "release", "release", "look settled"])
        #expect(mac.log.filter { $0.hasPrefix("type:") }.map { $0.dropFirst(5) }.joined() == "fresh")
    }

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
        // Once as usual, and once without asking the API to keep the conversation, in case that was the reason.
        let claude = FakeClaude([[.fail(bad)], [.fail(bad)], C.reply([C.text("Fine.")])])
        var config = FlightConfig()
        config.keepsFrom = 0
        let (f, e) = await fly(claude, config: config)
        #expect(e.ending == .failed("Nope") && claude.requests.count == 2 && claude.requests[1].body["thread"] == nil)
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
    func session(_ mac: FakeMac, _ welcome: MCPSession.Welcome = .allowed, asked: Events = Events(), id: String = "1", refusals: Refusals = Refusals()) -> MCPSession {
        MCPSession(id: id, cockpit: mac, policy: { SafetyPolicy() }, refusals: refusals,
                   hooks: .init(authorize: { asked.add(.say($0.name)); return welcome }, status: { _ in }))
    }
    func ask(_ s: MCPSession, _ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
        let line = String(decoding: try (["jsonrpc": "2.0", "id": 1, "method": .string(method), "params": params] as JSONValue).encoded(), as: UTF8.self)
        return try #require(await s.handle(line))
    }
    func call(_ s: MCPSession, _ name: String, _ args: JSONValue = [:]) async throws -> JSONValue {
        try #require(try await ask(s, "tools/call", ["name": .string(name), "arguments": args])["result"])
    }

    @Test func failedPictureKeepsResultsAndRequiresANewLook() async throws {
        let mac = FakeMac(), s = session(mac)
        _ = try await call(s, "look")
        mac.onSettledPicture = { throw ActionError.failed("No picture") }
        let steps: JSONValue = ["steps": [["action": "zoom", "region": [1, 1, 10, 10]],
                                          ["action": "left_click", "coordinate": [2, 2]]]]
        let result = try await call(s, "act", steps)
        let content = try #require(result["content"]?.array)
        let text = try #require(content.first?["text"]?.string)
        #expect(result["isError"] == true && content.count == 1)
        #expect(text.hasPrefix("1. zoom: OK\n2. left_click: OK\n") && text.contains("No picture"))
        #expect(text.contains("Do not replay") && text.contains("look") && !text.contains("Now:"))
        let before = mac.log
        #expect(before.last == "release")
        let again = try await call(s, "act", steps)
        #expect(again["isError"] == true && again["content"]?.array?.first?["text"]?.string?.contains("Call look first") == true)
        #expect(mac.log == before)
        mac.onSettledPicture = nil
        _ = try await call(s, "look")
        let next = try await call(s, "act", ["steps": [["action": "key", "text": "a"]]])
        #expect(next["isError"] == nil && next["content"]?.array?.last?["type"] == "image")
        #expect(mac.log.filter { $0.hasPrefix("left") || $0 == "zoom" } == ["zoom", "leftx1@2,2"])
    }

    @Test func failedPicturePreservesTypingFailureAndSkippedStep() async throws {
        let mac = FakeMac(), s = session(mac)
        _ = try await call(s, "look")
        mac.failOn = "type:example"
        mac.onSettledPicture = { throw ActionError.failed("No picture") }
        let result = try await call(s, "act", ["steps": [["action": "left_click", "coordinate": [1, 1]],
                                                         ["action": "type", "text": "example"], ["action": "key", "text": "Return"]]])
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        #expect(result["isError"] == true && result["content"]?.array?.count == 1)
        #expect(text.hasPrefix("1. left_click: OK\n2. type: Typing failed.") && text.contains("may already have been typed"))
        #expect(text.contains("\n3. key: " + BatchRunner.skippedAfterFailure) && text.contains("No picture"))
        #expect(!text.contains("example") && !mac.log.contains("key:Returnx1"))
        #expect(mac.log.filter { $0.hasPrefix("type:") } == ["type:example"])
    }

    @Test func stopDuringFinalPictureWithholdsItAndRequiresApprovalAgain() async throws {
        let mac = FakeMac(), asked = Events()
        let s = session(mac, asked: asked)
        _ = try await call(s, "look")
        mac.onSettledPicture = { [unowned s] in await s.stop() }
        let steps: JSONValue = ["steps": [["action": "left_click", "coordinate": [1, 1]]]]
        let result = try await call(s, "act", steps)
        #expect(result["isError"] == true && result["content"]?.array?.count == 1)
        #expect(result["content"]?.array?.first?["text"] == "1. left_click: OK")
        let again = try await call(s, "act", steps)
        #expect(asked.all.count == 2 && again["content"]?.array?.first?["text"]?.string?.contains("Call look first") == true)
        #expect(mac.log.filter { $0.hasPrefix("left") } == ["leftx1@1,1"])
    }

    @Test func warnsOnlyIfOnePieceTypingReachedDelivery() async throws {
        for secure in [true, false] {
            let mac = FakeMac(), s = session(mac)
            mac.info.isSecure = secure
            mac.failOn = "type:example"
            _ = try await call(s, "look")
            let result = try await call(s, "act", ["steps": [["action": "type", "text": "example"], ["action": "key", "text": "Return"]]])
            let text = try #require(result["content"]?.array?.first?["text"]?.string)
            #expect(result["isError"] == true && result["content"]?.array?.last?["type"] == "image")
            #expect(mac.log.contains("type:example") == !secure && !mac.log.contains("key:Returnx1"))
            #expect(text.contains("repeat") == !secure && !text.contains("example"))
            if !secure { #expect(text.contains("Typing failed.") && text.contains("may") && text.contains("typed") && text.contains("new picture")) }
        }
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
        let mac = FakeMac(), s = session(mac, .refused)
        let r = try await call(s, "look")
        #expect(r["isError"] == true && mac.log.isEmpty && !r["content"]!.array!.contains { $0["type"] == "image" })
    }
    @Test func aNoFollowsThemWhenTheyReconnect() async throws {
        let refusals = Refusals(), asked = Events()
        func knock(_ id: String, _ answer: MCPSession.Welcome) async throws -> Bool {  // each time a new connection with the same name
            let s = session(FakeMac(), answer, asked: asked, id: id, refusals: refusals)
            _ = try await ask(s, "initialize", ["clientInfo": ["name": "claude-code"]])
            return try await call(s, "look")["isError"] == nil
        }
        #expect(try await knock("100@1", .refused) == false && asked.all.count == 1)
        for _ in 0..<5 { #expect(try await knock("100@1", .allowed) == false && asked.all.count == 1) }
        #expect(try await knock("200@1", .allowed) && asked.all.count == 2)  // the same name, someone else
        refusals.lift(Refusal(requester: Requester(id: "100@1", name: "")))
        #expect(try await knock("100@1", .allowed) && asked.all.count == 3)
        // Not being asked at all is not a no.
        #expect(try await knock("300@1", .busy) == false)
        #expect(try await knock("300@1", .allowed))
    }
    @Test func grantReturnsAFreshPictureBeforeAnotherAction() async throws {
        let mac = FakeMac(), s = session(mac)
        mac.info.needsAccess = true
        _ = try await call(s, "look")
        let steps: JSONValue = ["steps": [["action": "read_controls"], ["action": "key", "text": "Return"]]]
        let r = try await call(s, "act", steps)
        #expect(r["isError"] == true && r["content"]?.array?.last?["type"] == "image")
        #expect(mac.log == ["look", "macOS asks:Notes", "done asking", "release", "release", "look settled"])
        let retry = try await call(s, "act", steps)
        #expect(retry["isError"] == nil && mac.log.suffix(3) == ["outline", "key:Returnx1", "look settled"])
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

private extension BatchItem { var isClick: Bool { if case .call(let c) = self { return c.name == "left_click" }; return false } }
