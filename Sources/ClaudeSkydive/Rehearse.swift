import AVFoundation
import AppKit
import SkydiveCore
import SkydiveMac

/// Tries voice mode against its checklist without a microphone, a loudspeaker, another app or the network.
///
/// The real parts run: speech recognition, the voice, turn-taking, the app's own state and Claude's engine. Three things
/// are stand-ins: the room (a synthetic voice plays the person, and Claude's voice can be made to echo), the Mac (steps
/// are written down, not done) and Claude (it answers from a script, with pauses like the real one).
@MainActor enum Rehearse {
    /// A Mac where every step takes a moment and is only written down.
    final class StageMac: Cockpit, @unchecked Sendable {
        private let lock = NSLock()
        private var _steps: [(time: Double, what: String)] = []
        private var _target = TargetInfo(appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea")
        let room: RehearsalRoom
        var ask: (@Sendable (ApprovalRequest) async -> Bool)?
        init(_ room: RehearsalRoom) { self.room = room }

        var steps: [(time: Double, what: String)] { lock.withLock { _steps } }
        var target: TargetInfo { get { lock.withLock { _target } } set { lock.withLock { _target = newValue } } }

        func snapshot(settled: Bool) async throws -> Snapshot {
            Snapshot(jpeg: Data("picture".utf8), mapper: DisplayMapper(image: Size(1000, 600), display: Rect(0, 0, 2000, 1200)), appName: target.appName, watch: 0)
        }
        func zoom(_ region: Rect, on snapshot: Snapshot) async throws -> Data { Data("zoom".utf8) }
        func target(of action: ComputerAction, on snapshot: Snapshot) async -> TargetInfo { target }
        func frontTarget() async -> TargetInfo { target }
        func aim(at p: Point, on snapshot: Snapshot) async throws {}
        func perform(_ action: ComputerAction, on snapshot: Snapshot) async throws -> String {
            lock.withLock { _steps.append((room.now, "\(action)".prefix(40).description)) }
            try await Task.sleep(for: .milliseconds(600))
            return "OK"
        }
        func type(_ text: String) async throws { lock.withLock { _steps.append((room.now, "type \(text)")) } }
        func releaseEverything() async {}
        func draw(_ drawing: Drawing, on snapshot: Snapshot) async {}
        func open(_ what: String) async throws -> String {
            // Like a real Mac, it knows apps by their names only: "the calendar" is for Claude to work out.
            guard ["notes", "calendar", "mail", "safari"].contains(what.lowercased()) else { throw ActionError.failed("There is no app called “\(what)” on this Mac.") }
            lock.withLock { _steps.append((room.now, "open \(what)")) }
            return "\(what) is in front."
        }
        func outline(on snapshot: Snapshot) async -> String { "" }
        func switchDisplay(to index: Int) async throws {}
        func approve(_ request: ApprovalRequest) async -> Bool { await ask?(request) ?? false }
        func watchMark() async -> Int? { 0 }
        func handsOnCount() async -> Int { 0 }
        func waitForHandsOff() async {}
    }

    /// Claude, from a script. `answer` gets what the person said last and how many requests came before.
    final class ScriptedClaude: ModelClient, @unchecked Sendable {
        enum Part: Equatable, Sendable { case words(String), note(String), click, send }
        private let lock = NSLock()
        private var _asked: [String] = []
        private let answer: @Sendable (_ said: String, _ turn: Int) -> [Part]
        /// How long the real Claude takes to start answering. Measured live, not here.
        var thinks = Duration.milliseconds(600)
        init(_ answer: @escaping @Sendable (String, Int) -> [Part]) { self.answer = answer }

        /// Everything the person's side of each request said, newest last.
        var asked: [String] { lock.withLock { _asked } }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<JSONValue, any Error> {
            let last = request.body["messages"]?.array?.last?["content"]?.array ?? []
            let said = last.compactMap { $0["text"]?.string }.filter { $0.hasPrefix("The person") }.joined(separator: " | ")
            let turn = lock.withLock { () -> Int in _asked.append(said); return _asked.count - 1 }
            if ProcessInfo.processInfo.environment["SKYDIVE_TRACE"] != nil {
                print("      request \(turn): " + last.compactMap { $0["text"]?.string ?? $0["content"]?.array?.first?["text"]?.string }.joined(separator: " | ").prefix(300))
            }
            let parts = answer(said, turn), thinks = self.thinks
            return AsyncThrowingStream { c in
                let t = Task {
                    do {
                        try await Task.sleep(for: thinks)
                        c.yield(["type": "message_start", "message": ["id": .string("msg\(turn)"), "usage": ["input_tokens": 100, "output_tokens": 1]]])
                        var calls = false
                        for (i, p) in parts.enumerated() {
                            func block(_ start: JSONValue, _ deltas: [JSONValue], gap: Duration) async throws {
                                c.yield(["type": "content_block_start", "index": .int(i), "content_block": start])
                                for d in deltas { c.yield(["type": "content_block_delta", "index": .int(i), "delta": d]); try await Task.sleep(for: gap) }
                                c.yield(["type": "content_block_stop", "index": .int(i)])
                            }
                            // About as fast as Claude writes.
                            func pieces(_ s: String) -> [String] { s.split(separator: " ", omittingEmptySubsequences: false).enumerated().map { ($0 == 0 ? "" : " ") + $1 } }
                            switch p {
                            case .words(let s):
                                try await block(["type": "text", "text": ""], pieces(s).map { ["type": "text_delta", "text": .string($0)] }, gap: .milliseconds(25))
                            case .note(let s):
                                try await block(["type": "thinking", "thinking": "", "signature": ""],
                                                pieces(s).map { ["type": "thinking_delta", "thinking": .string($0)] } + [["type": "signature_delta", "signature": "sig"]], gap: .milliseconds(25))
                            case .click, .send:
                                calls = true
                                let input = p == .click ? #"{"coordinate":[500,300]}"# : #"{"text":"cmd+shift+d"}"#
                                try await block(["type": "tool_use", "id": .string("call\(turn)_\(i)"), "name": p == .click ? "left_click" : "key", "toolset_name": "computer", "input": [:]],
                                                [["type": "input_json_delta", "partial_json": .string(input)]], gap: .milliseconds(40))
                            }
                        }
                        c.yield(["type": "message_delta", "delta": ["stop_reason": calls ? "tool_use" : "end_turn"], "usage": ["output_tokens": 20]])
                        c.yield(["type": "message_stop"])
                        c.finish()
                    } catch { c.finish(throwing: CancellationError()) }
                }
                c.onTermination = { _ in t.cancel() }
            }
        }
    }

    /// One conversation on a fresh stage.
    @MainActor final class Scene {
        let room = RehearsalRoom(), mac: StageMac, claude: ScriptedClaude, model: AppModel
        private let person: AppleVoice
        private var lastWord = 0.0
        init(person: AppleVoice, echo: Float = 0.02, cancelsEcho: Bool = true, _ answer: @escaping @Sendable (String, Int) -> [ScriptedClaude.Part]) {
            self.person = person
            mac = StageMac(room)
            claude = ScriptedClaude(answer)
            (room.echo, room.cancelsEcho) = (echo, cancelsEcho)
            model = AppModel(live: false, prefs: Prefs(), client: claude, stage: .init(mac: mac, sound: room))
            mac.ask = { [model] r in await model.approval(r) }
            if ProcessInfo.processInfo.environment["SKYDIVE_TRACE"] != nil {
                model.trace = { [room] s in print(String(format: "      %6.2f  ", room.now) + s.prefix(200)) }
            }
        }

        func open() async -> Bool {
            model.toggleTalk()
            return await until(15) { self.model.talk == .on }
        }
        func close() { model.endTalk(); model.stop() }

        /// The person says this, starting now. Returns when their last word ends, on the room's clock.
        @discardableResult func say(_ text: String, pauses: [Double] = []) async -> Double {
            // "A | B" puts a pause between the two halves.
            var sound: [Float] = []
            for (i, part) in text.components(separatedBy: " | ").enumerated() {
                if i > 0 { sound += [Float](repeating: 0, count: Int((pauses.indices.contains(i - 1) ? pauses[i - 1] : 1.0) * VoiceLine.rate)) }
                // The synthesiser's own silence before and after is taken off, so a pause is as long as it says.
                var voice = (await person.make(part, rate: VoiceLine.rate)?.samples ?? []).map { $0 * 0.6 }
                while let last = voice.last, abs(last) < 0.003 { voice.removeLast() }
                voice.removeFirst(voice.firstIndex { abs($0) >= 0.003 } ?? 0)
                sound += voice
            }
            lastWord = room.speak(sound)
            return lastWord
        }
        func noise(_ sound: [Float]) { room.speak(sound) }

        func until(_ limit: Double, _ done: @escaping @MainActor () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(limit)
            while ContinuousClock.now < deadline {
                if done() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return done()
        }
        /// Until Claude has finished working and talking.
        func settle(_ limit: Double = 25) async {
            _ = await until(limit) { self.room.now > self.lastWord + 1.2 && !self.model.isWorking && !self.model.claudeTalking && self.model.hearing.isEmpty }
            await room.wait(0.4)
        }
    }

    struct Result { var id: String, what: String, measured: String, passed: Bool }

    nonisolated static let long = "Sure. On Monday you have the dentist at nine, then a team meeting at eleven that runs for an hour. After lunch there is the budget review at two, "
        + "and your flight to Denver leaves at six thirty in the evening, so you should leave for the airport by four."

    static func run(_ folder: URL) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        // A different voice from Claude's, so the two can be told apart when listening to the recordings.
        let other = english.first { $0.name.hasPrefix("Daniel") } ?? english.first { $0.name.hasPrefix("Karen") }
        let person = AppleVoice(voice: other?.identifier)
        var results: [Result] = []
        func note(_ id: String, _ what: String, _ measured: String, _ passed: Bool) {
            results.append(Result(id: id, what: what, measured: measured, passed: passed))
            print("\(passed ? "PASS" : "FAIL")  \(id)  \(what): \(measured)")
        }
        let only = ProcessInfo.processInfo.environment["SKYDIVE_ONLY"]?.components(separatedBy: ",")
        func wanted(_ ids: String...) -> Bool { only.map { o in ids.contains { o.contains($0) } } ?? true }
        func keep(_ s: Scene, _ name: String) { try? Self.wav(s.room.recording, VoiceLine.rate).write(to: folder.appendingPathComponent(name + ".wav")) }
        func f(_ x: Double?) -> String { x.map { String(format: "%.2f s", $0) } ?? "never" }
        let chat: @Sendable (String, Int) -> [ScriptedClaude.Part] = { _, _ in [.words("Paris. Anything else you want to know?")] }

        // T-01, T-05, S (local part): a finished sentence is answered promptly, and its first word is kept.
        if wanted("T-01", "T-05") {
            let s = Scene(person: person, chat)
            guard await s.open() else { return print("FAIL  voice mode did not start: \(s.model.reply)") }
            var gaps: [Double] = [], firsts: [Double] = [], heard = ""
            for q in ["Spotify is what I want to ask about. What is the capital of France?", "What is the capital of France?", "Tell me the capital of France."] {
                let end = await s.say(q), before = s.claude.asked.count
                _ = await s.until(6) { s.claude.asked.count > before }
                gaps.append(s.room.now - end)
                if heard.isEmpty { heard = s.claude.asked.last ?? "" }
                if let t = await s.room.waitUntilClaude(talks: true, from: end, limit: 6) { firsts.append(t - end) }
                await s.settle()
            }
            let turnEnd = gaps.sorted()[gaps.count / 2] - 0, first = firsts.sorted().dropFirst(firsts.count / 2).first
            note("T-01", "finished sentence → the turn ends", "median \(f(turnEnd)) after the last word (limit 0.60 s)", turnEnd <= 0.6)
            note("T-05", "first syllable is kept", "heard “\(heard.suffix(80))”", heard.contains("Spotify"))
            note("S-00", "local share of the wait (script answers after 0.60 s)", "first sound \(f(first)) after the last word; \(f(first.map { $0 - 0.6 })) of it is this Mac", (first ?? 9) <= 1.4)
            keep(s, "1-chat"); s.close()
        }

        // T-02: a pause in the middle of a sentence is not the end.
        if wanted("T-02") {
            let s = Scene(person: person, chat)
            _ = await s.open()
            var turns: [String] = []
            for q in ["Open Notes and | write down that the meeting moved to Friday.", "Find the email from Dana and then | forward it to my manager.",
                      "I want you to | open the calendar.", "Search the web for | cheap flights to Denver."] {
                let before = s.claude.asked.count
                await s.say(q, pauses: [1.0])
                await s.settle()
                turns.append("\(s.claude.asked.count - before): “\(s.claude.asked.dropFirst(before).first?.replacingOccurrences(of: "The person says, out loud: ", with: "") ?? "")”")
            }
            note("T-02", "1.0 s pause mid-sentence → still one turn", turns.joined(separator: "; "), turns.allSatisfy { $0.hasPrefix("1:") })
            keep(s, "2-pause"); s.close()
        }

        // T-03: something added after a finished sentence still reaches Claude, as one conversation.
        if wanted("T-03") {
            let s = Scene(person: person) { said, _ in [.words(said.lowercased().contains("lunch") ? "Okay, the calendar is open and lunch is on Friday." : "Opening the calendar.")] }
            _ = await s.open()
            await s.say("Open the calendar. | And add lunch on Friday.", pauses: [0.9])
            await s.settle()
            let all = s.claude.asked.joined(separator: " ").lowercased()
            let last = s.model.reply
            note("T-03", "more after a finished sentence → Claude gets all of it", "requests: \(s.claude.asked.count); last reply “\(last)”",
                 all.contains("calendar") && all.contains("lunch") && last.contains("lunch"))
            keep(s, "3-addition"); s.close()
        }

        // T-04: noise is not a turn.
        if wanted("T-04") {
            let s = Scene(person: person, chat)
            _ = await s.open()
            let rate = VoiceLine.rate
            s.noise((0..<Int(0.05 * rate)).map { _ in Float.random(in: -0.5...0.5) }); await s.room.wait(1.2)                              // a click
            s.noise((0..<Int(0.35 * rate)).map { Float.random(in: -0.3...0.3) * Float(sin(Double($0) / (0.35 * rate) * .pi)) }); await s.room.wait(1.5)  // a cough
            s.noise((0..<Int(3 * rate)).map { 0.03 * Float(sin(Double($0) * 2 * .pi * 120 / rate)) }); await s.room.wait(4.5)               // a hum
            note("T-04", "click, cough and hum → no turn", "\(s.claude.asked.count) requests", s.claude.asked.isEmpty)
            keep(s, "4-noise"); s.close()
        }

        // W-01, W-02, W-03, W-04: it talks while it works, and can be redirected mid-task.
        if wanted("W-01", "W-02", "W-03", "W-04") {
            let s = Scene(person: person) { said, turn in
                if said.lowercased().contains("notes") { return turn < 9 && !said.isEmpty ? [.words("Okay, Notes instead."), .click] : [.words("It’s in Notes now.")] }
                switch turn {
                case 0: return [.words("Sure, opening the browser."), .click, .click]
                case 1: return [.note("The browser is open. Looking for the page now."), .click, .click, .click, .click]
                default: return [.words("It’s in Notes now.")]
                }
            }
            _ = await s.open()
            let end = await s.say("Put my shopping list on the web.")
            let firstSound = await s.room.waitUntilClaude(talks: true, from: end, limit: 6)
            _ = await s.until(8) { s.mac.steps.count >= 1 }
            let firstStep = s.mac.steps.first?.time
            note("W-01", "first words before the first step is done", "voice at \(f(firstSound.map { $0 - end })), first step at \(f(firstStep.map { $0 - end }))",
                 firstSound != nil && firstStep != nil && firstSound! <= firstStep! + 0.6)
            _ = await s.until(10) { s.claude.asked.count >= 2 && s.mac.steps.count >= 3 }
            let noteSound = await s.room.waitUntilClaude(talks: true, from: s.room.now - 1.5, limit: 4)
            note("W-02", "notes between steps are spoken", "second reply’s note heard: \(noteSound != nil), panel shows “\(s.model.reply.prefix(60))”", noteSound != nil && s.model.reply.contains("browser is open"))
            // Now change the plan while it is clicking.
            let began = s.room.now, stepsBefore = s.mac.steps.count
            let saidBy = await s.say("Oh no, instead of the browser, use Notes.")
            _ = await s.until(8) { s.claude.asked.contains { $0.lowercased().contains("notes") } }
            let during = s.mac.steps.filter { $0.time > began + 0.9 && $0.time < saidBy + 0.3 }.count
            await s.settle()
            let skipped = 6 - s.mac.steps.prefix { $0.time < saidBy + 0.6 }.count
            let got = s.claude.asked.first { $0.lowercased().contains("notes") } ?? ""
            note("W-03", "“instead of the browser, use Notes” mid-task", "steps left undone: \(skipped), then “\(s.model.reply)”; Claude was told: “\(got.prefix(70))…”",
                 skipped >= 1 && got.contains("out loud") && s.model.reply.contains("Notes"))
            note("W-04", "no new step while the person is talking", "\(during) steps began between their first words being read and their last word (had done \(stepsBefore))", during == 0)
            keep(s, "5-redirect"); s.close()
        }

        // B-01, B-02: talking over Claude.
        if wanted("B-01", "B-02") {
            let s = Scene(person: person) { said, turn in turn == 0 ? [.words(long)] : [.words("Tuesday is free.")] }
            _ = await s.open()
            let end = await s.say("What’s on my calendar on Monday?")
            guard let start = await s.room.waitUntilClaude(talks: true, from: end, limit: 6) else { return print("FAIL  B: Claude never spoke") }
            await s.room.wait(2.5)
            let cutAt = s.room.now
            let loudBefore = s.room.history.filter { $0.time > cutAt - 1 && $0.time < cutAt }.map(\.claude).max() ?? 0
            await s.say("Actually, what about Tuesday?")
            let lower = await s.until(3) { (s.room.history.suffix(3).map(\.claude).max() ?? 1) < loudBefore * 0.45 } ? s.room.now : nil
            let silent = await s.room.waitUntilClaude(talks: false, from: cutAt, limit: 4)
            await s.settle()
            let got = s.claude.asked.last ?? ""
            note("B-01", "talked over → lower within 0.3 s, silent within 1.0 s", "lower after \(f(lower.map { $0 - cutAt })), silent after \(f(silent.map { $0 - cutAt })) (spoke from \(f(start - end)))",
                 (lower.map { $0 - cutAt } ?? 9) <= 0.35 && (silent.map { $0 - cutAt } ?? 9) <= 1.0)
            note("B-02", "Claude is told where it was cut off", "“\(got.prefix(60))… \(got.suffix(70))”", got.contains("cut in") && got.lowercased().contains("tuesday") && got.contains("heard up to") && !got.contains("airport"))
            keep(s, "6-talk-over"); s.close()
        }

        // B-03: a nod does not stop it.
        if wanted("B-03") {
            let s = Scene(person: person) { _, _ in [.words(long)] }
            _ = await s.open()
            let end = await s.say("What’s on my calendar on Monday?")
            _ = await s.room.waitUntilClaude(talks: true, from: end, limit: 6)
            await s.room.wait(2.0); let a = s.room.now
            await s.say("Mm-hmm."); await s.room.wait(2.2)
            await s.say("Okay."); await s.room.wait(2.0)
            let gap = s.room.whenClaude(talks: false, from: a, quiet: 0.6)
            let stillTalking = s.model.claudeTalking
            await s.settle()
            note("B-03", "“mm-hmm” and “okay” while it speaks → it goes on", "requests: \(s.claude.asked.count), fell silent: \(gap != nil && gap! < s.room.now - 3 ? f(gap! - a) : "no"), still talking after both: \(stillTalking)",
                 s.claude.asked.count == 1 && stillTalking)
            keep(s, "7-nods"); s.close()
        }

        // B-04: its own voice, coming back loudly through the microphone, is not a person.
        if wanted("B-04") {
        var whole = 0.0  // how long the answer takes when nothing comes back
        for (name, echo, cancels) in [("", Float(0), true), ("as left over by good echo cancelling", Float(0.03), true), ("with poor echo cancelling", Float(0.15), true),
                                      ("with echo cancelling that fails without saying so", Float(0.5), true), ("with devices that offer none", Float(0.5), false)] {
            let s = Scene(person: person, echo: echo, cancelsEcho: cancels) { said, _ in said.contains("hear me") ? [.words("Yes, I can hear you.")] : [.words(long)] }
            _ = await s.open()
            let end = await s.say("What’s on my calendar on Monday?")
            _ = await s.room.waitUntilClaude(talks: true, from: end, limit: 6)
            await s.settle(30)
            // Counted at full loudness only: a voice that lowers itself for its own echo is not a pass.
            let loud = s.room.history.map(\.claude).max() ?? 0
            let secondsHeard = Double(s.room.history.filter { $0.claude > loud * 0.3 }.count) * 0.02
            if echo == 0 { whole = secondsHeard; s.close(); continue }
            note("B-04", "own voice in the microphone, \(name)", "requests: \(s.claude.asked.count), at full voice for \(f(secondsHeard)) of \(f(whole))",
                 s.claude.asked.count == 1 && secondsHeard > whole * 0.9)
            if !cancels {
                // It hears nothing while it talks, but it must hear again as soon as it stops.
                await s.say("Can you hear me now?")
                await s.settle()
                note("B-05", "without echo cancelling: one at a time, and it listens again afterwards", "can be talked over: \(s.model.canTalkOver); then heard “\(s.claude.asked.last?.suffix(22) ?? "")” and said “\(s.model.reply)”",
                     !s.model.canTalkOver && s.model.reply.contains("hear you"))
            }
            keep(s, "8-echo-\(Int(echo * 100))\(cancels ? "" : "-none")"); s.close()
        }
        }

        // W-05, W-06, W-07: stop, be quiet, hold on.
        func working() -> Scene {
            Scene(person: person) { said, turn in
                if said.lowercased().contains("go on") { return [.words("Carrying on."), .click] }
                return turn < 6 ? [.note("Step \(turn + 1) is done. On to the next part of the long job."), .click, .click, .click] : [.words("All done.")]
            }
        }
        if wanted("W-05") {
            let s = working()
            _ = await s.open()
            await s.say("Tidy up all my files.")
            _ = await s.until(8) { s.mac.steps.count >= 2 }
            let end = await s.say("Stop.")
            let stopped = await s.until(4) { !s.model.isWorking } ? s.room.now : nil
            let after = s.mac.steps.filter { $0.time > end + 0.3 }.count
            await s.room.wait(1.5)
            let later = s.mac.steps.filter { $0.time > end + 1.0 }.count
            note("W-05", "“stop” → work ends within 1.0 s", "stopped \(f(stopped.map { $0 - end })) after the word; steps begun after it: \(after), a second later: \(later); panel “\(s.model.reply)”",
                 (stopped.map { $0 - end } ?? 9) <= 1.0 && later == 0)
            keep(s, "9-stop"); s.close()
        }
        if wanted("W-08") {
            // Twelve steps in a row and not a word: the only voice is the person's. A step begins every 0.6 s unless something holds the hands.
            let s = Scene(person: person) { _, turn in turn == 0 ? Array(repeating: .click, count: 12) : [.words("All done.")] }
            _ = await s.open()
            await s.say("Tidy up all my files.")
            _ = await s.until(8) { s.mac.steps.count >= 2 }
            _ = await s.say("Okay.")
            _ = await s.until(25) { !s.model.isWorking }
            let times = s.mac.steps.map(\.time)
            let gap = zip(times.dropFirst(), times).map { $0 - $1 }.max() ?? 9
            let messages = s.claude.asked.filter { !$0.isEmpty }.count
            note("W-08", "“okay” while it works in silence → it carries on", "messages to Claude: \(messages); longest wait between steps: \(f(gap)) (0.6 s when nothing holds it); steps done: \(times.count) of 12; ended with “\(s.model.reply)”",
                 messages == 1 && gap <= 0.8 && times.count == 12 && s.model.reply == "All done.")
            keep(s, "13-nod-at-work"); s.close()
        }
        if wanted("W-09") {
            let s = Scene(person: person, chat)
            _ = await s.open()
            let end = await s.say("Scroll down.")
            _ = await s.until(6) { !s.mac.steps.isEmpty }
            let step = s.mac.steps.first
            let sound = await s.room.waitUntilClaude(talks: true, from: end, limit: 4)
            await s.settle()
            note("W-09", "“scroll down” runs without Claude, and is confirmed aloud", "requests: \(s.claude.asked.count); step “\(step?.what.prefix(20) ?? "none")” \(f(step.map { $0.time - end })) after the last word; heard: \(sound != nil), “\(s.model.reply)”",
                 s.claude.asked.isEmpty && s.mac.steps.count == 1 && step!.what.hasPrefix("scroll") && step!.time - end <= 1.5 && sound != nil && s.model.reply == "Scrolled down.")
            keep(s, "14-instant"); s.close()
        }
        if wanted("W-06") {
            let s = working()
            _ = await s.open()
            await s.say("Tidy up all my files.")
            _ = await s.until(8) { s.mac.steps.count >= 2 }
            let end = await s.say("Be quiet.")
            await s.room.wait(1.0)
            let from = s.room.now, before = s.mac.steps.count
            _ = await s.until(20) { !s.model.isWorking }
            let sound = s.room.history.filter { $0.time > from && $0.claude > 0.003 }.count
            note("W-06", "“be quiet” → silent, work goes on", "sound after it: \(f(Double(sound) * 0.02)); steps done after it: \(s.mac.steps.count - before); ended with “\(s.model.reply)” (said at \(f(end)))",
                 sound == 0 && s.mac.steps.count - before >= 3 && s.model.reply == "All done.")
            keep(s, "10-quiet"); s.close()
        }
        if wanted("W-07") {
            let s = working()
            _ = await s.open()
            await s.say("Tidy up all my files.")
            _ = await s.until(8) { s.mac.steps.count >= 2 }
            let end = await s.say("Hold on.")
            let paused = await s.until(4) { !s.model.isWorking }
            await s.room.wait(2.5)
            let whileWaiting = s.mac.steps.filter { $0.time > end + 1.0 }.count
            await s.say("Go on.")
            let resumed = await s.until(6) { s.claude.asked.last?.lowercased().contains("go on") == true && s.mac.steps.contains { $0.time > end + 2.5 } }
            note("W-07", "“hold on” → waits; “go on” → carries on", "paused: \(paused), steps while waiting: \(whileWaiting), carried on: \(resumed)", paused && whileWaiting == 0 && resumed)
            keep(s, "11-hold-on"); s.close()
        }

        // Q-01: a question is asked aloud, and only clear words are a yes.
        if wanted("Q-01") {
            let s = Scene(person: person) { _, turn in turn == 0 ? [.words("The email is written. Sending it now."), .send] : [.words("Sent.")] }
            s.mac.target = TargetInfo(appName: "Mail", bundleID: "com.apple.mail", role: "AXTextArea")
            _ = await s.open()
            await s.say("Send the email to Dana.")
            let askedAloud = await s.until(8) { s.model.question != nil }
            let q = s.model.question?.text ?? ""
            _ = await s.until(6) { s.model.claudeTalking }; _ = await s.until(8) { !s.model.claudeTalking }
            await s.room.wait(0.5)
            await s.say("Yes.")
            await s.room.wait(2.5)
            let afterYes = s.model.question != nil && s.mac.steps.isEmpty
            _ = await s.until(6) { !s.model.claudeTalking }; await s.room.wait(0.6)
            await s.say("Go ahead.")
            let sent = await s.until(6) { !s.mac.steps.isEmpty }
            await s.settle()
            note("Q-01", "question aloud; “yes” is not enough, “go ahead” is", "asked “\(q)”: \(askedAloud); still waiting after “yes”: \(afterYes); done after “go ahead”: \(sent)", askedAloud && afterYes && sent)
            keep(s, "12-question"); s.close()
        }
        // Q-02: Claude's own voice must never be able to answer its own question.
        if wanted("Q-02") {
            let s = Scene(person: person, echo: 0.5) { _, turn in turn == 0 ? [.words("I will go ahead and send it."), .send] : [.words("Not sent.")] }
            s.mac.target = TargetInfo(appName: "Mail", bundleID: "com.apple.mail", role: "AXTextArea")
            _ = await s.open()
            await s.say("Send the email to Dana.")
            _ = await s.until(8) { s.model.question != nil }
            await s.room.wait(5)
            note("Q-02", "Claude saying “go ahead” loudly into the microphone is not a yes", "question still open: \(s.model.question != nil), steps: \(s.mac.steps.count)", s.model.question != nil && s.mac.steps.isEmpty)
            keep(s, "13-own-yes"); s.close()
        }

        // U-02: typing during a voice conversation is answered aloud.
        if wanted("U-02") {
            let s = Scene(person: person, chat)
            _ = await s.open()
            let t = s.room.now
            s.model.send("What is the capital of France?")
            let spoke = await s.room.waitUntilClaude(talks: true, from: t, limit: 6)
            await s.settle()
            note("U-02", "typed message in voice mode → answered aloud", "voice after \(f(spoke.map { $0 - t })), told Claude: “\(s.claude.asked.last?.prefix(50) ?? "")”",
                 spoke != nil && s.claude.asked.last?.hasPrefix("The person says: ") == true)
            s.close()
        }

        // U-01: each state is told apart by what the app itself reports.
        if wanted("U-01") {
            let s = Scene(person: person) { _, _ in [.words(long)] }
            var seen: Set<String> = []
            s.model.toggleTalk(); if s.model.talk == .starting { seen.insert("starting") }
            _ = await s.until(15) { s.model.talk == .on }; if s.model.talk == .on, !s.model.claudeTalking, s.model.hearing.isEmpty { seen.insert("listening") }
            await s.say("What’s on my calendar on Monday?")
            if await s.until(4, { !s.model.hearing.isEmpty }) { seen.insert("hearing") }
            if await s.until(4, { s.model.isWorking && !s.model.claudeTalking }) { seen.insert("thinking") }
            if await s.until(6, { s.model.claudeTalking && s.model.claudeLevel > 0 }) { seen.insert("speaking") }
            s.model.toggleTalkMute(); if s.model.talkMuted { seen.insert("muted") }
            await s.say("Can you hear me?"); await s.room.wait(2.5)
            let deaf = s.claude.asked.count == 1
            s.model.endTalk(); if !s.model.isTalking { seen.insert("ended") }
            note("U-01", "starting, listening, hearing, thinking, speaking, muted, ended", "seen: \(seen.sorted().joined(separator: ", ")); heard nothing while muted: \(deaf)", seen.count == 7 && deaf)
            s.close()
        }

        // E-01: failing in plain words, with typing still working.
        if wanted("E-01") {
            let s = Scene(person: person, chat)
            s.room.startProblem = "Turn on Microphone for Claude Skydive in System Settings, under Privacy & Security, to talk to it."
            s.model.toggleTalk()
            _ = await s.until(15) { s.model.talk == .off }
            let first = s.model.reply
            s.model.send("What is the capital of France?")
            _ = await s.until(6) { s.model.reply.contains("Paris") }
            let typed = s.model.reply.contains("Paris")
            let t = Scene(person: person, chat)
            _ = await t.open()
            t.room.unplug("The microphone or speakers changed, and voice mode couldn’t carry on with the new ones.")
            _ = await t.until(4) { t.model.talk == .off }
            note("E-01", "no permission, or the microphone goes away → plain words, typing works", "“\(first)”; typing then answered: \(typed); unplugged: “\(t.model.reply)”",
                 first.contains("Microphone") && typed && t.model.talk == .off && t.model.reply.contains("microphone"))
            s.close(); t.close()
        }

        let failed = results.filter { !$0.passed }
        print("\n\(results.count - failed.count) of \(results.count) passed." + (failed.isEmpty ? "" : " Failed: " + failed.map(\.id).joined(separator: ", ")))
        let table = results.map { "| \($0.id) | \($0.what) | \($0.measured.replacingOccurrences(of: "|", with: "/")) | \($0.passed ? "pass" : "FAIL") |" }.joined(separator: "\n")
        try? ("| id | check | measured | result |\n|---|---|---|---|\n" + table + "\n").write(to: folder.appendingPathComponent("results.md"), atomically: true, encoding: .utf8)
    }

    /// 16-bit mono.
    static func wav(_ samples: [Float], _ rate: Double) -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + samples.count * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(UInt32(samples.count * 2))
        for s in samples { put(Int16(max(-1, min(1, s)) * 32767)) }
        return d
    }
}
