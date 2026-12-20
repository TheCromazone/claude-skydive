import Foundation
import Testing
@testable import SkydiveCore

private typealias C = FakeClaude

/// Feeds sound in the slices a microphone gives. Each glance is answered with `words`. Returns what happened, and when.
/// From 0.05 up it is a voice, which rises and falls with its syllables. Below that it is as even as a fan.
@discardableResult
private func feed(_ t: inout TurnTaker, _ level: Float, _ seconds: Double, over claude: Float? = nil, words: String = "") -> [(TurnTaker.Event, Double)] {
    var out: [(TurnTaker.Event, Double)] = []
    for i in 0..<Int((seconds / 0.02).rounded()) {
        for e in t.hear(level >= 0.05 && i % 8 >= 5 ? level * 0.2 : level, for: 0.02, over: claude) {
            if e == .glance { t.read(words, upTo: t.now) }
            out.append((e, t.now))
        }
    }
    return out
}

@Suite struct TurnTaking {
    /// Says `words` for a second, then stays quiet. Returns how long after the last word the turn ended.
    private func quietNeeded(for words: String, waiting: Double = 4) -> Double? {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        feed(&t, 0.1, 1.0, words: words)
        let spoke = t.now
        return feed(&t, 0.001, waiting, words: words).first { $0.0 == .ended(words) }.map { $0.1 - spoke }
    }

    @Test func aFinishedSentenceEndsTheTurnAfterHalfASecond() throws {
        var t = TurnTaker()
        #expect(feed(&t, 0.001, 0.3).isEmpty)
        #expect(feed(&t, 0.1, 1.0, words: "Open Notes.").first?.0 == .began)
        #expect(t.isTalking)
        let waited = try #require(quietNeeded(for: "Open Notes."))
        #expect(waited >= 0.5 && waited < 0.6)
    }

    @Test func aSentenceThatGoesOnGetsMoreTime() throws {
        let and = try #require(quietNeeded(for: "Open Notes and"))
        #expect(and >= 2.0 && and < 2.1)
        let unsure = try #require(quietNeeded(for: "Click on that."))
        #expect(unsure >= 1.2 && unsure < 1.3)
    }

    @Test func stopDoesNotWaitToSeeWhetherMoreFollows() throws {
        for words in ["Stop.", "Hold on.", "Be quiet."] {
            let waited = try #require(quietNeeded(for: words), "\(words)")
            #expect(waited < 0.4, "\(words)")
        }
    }

    @Test func aClickIsNotAVoice() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        #expect(feed(&t, 0.3, 0.04).isEmpty)
        #expect(feed(&t, 0.001, 1).isEmpty)
        #expect(!t.isTalking)
    }

    @Test func soundWithoutWordsIsNothing() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        feed(&t, 0.1, 0.8)
        let after = feed(&t, 0.001, 1.5)
        #expect(after.contains { $0.0 == .nothing })
        #expect(!after.contains { if case .ended = $0.0 { return true }; return false })
        #expect(!t.isTalking)
    }

    @Test func aVoiceThatNeverSaysAnythingNewIsGivenUpOn() throws {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        let events = feed(&t, 0.1, 5, words: "La la la.")
        let end = try #require(events.first { $0.0 == .ended("La la la.") })
        #expect(end.1 > 3 && end.1 < 4.2)
    }

    @Test func wordsAreReadWhileSomeoneIsStillTalking() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        let glances = feed(&t, 0.1, 2, words: "Stop").filter { $0.0 == .glance }
        #expect(glances.count >= 3)  // a "stop" in the middle of a long sentence must not wait for its end
    }

    @Test func aReadingFromBeforeTheLastWordDoesNotEndTheTurn() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        feed(&t, 0.1, 0.1)
        let early = t.now
        for i in 0..<40 { _ = t.hear(i % 8 < 5 ? 0.1 : 0.02, for: 0.02) }  // glances go unanswered: the recogniser is slow
        #expect(t.isTalking)
        t.read("Open Notes.", upTo: early)  // the reading of the first half arrives late
        var ended = false
        for _ in 0..<40 { if t.hear(0.001, for: 0.02).contains(where: { if case .ended = $0 { return true }; return false }) { ended = true } }
        #expect(!ended)
    }

    @Test func ittakesLongerToCountAsAVoiceWhileClaudeTalks() {
        var alone = TurnTaker(), over = TurnTaker()
        feed(&alone, 0.001, 0.3); feed(&over, 0.001, 0.3, over: 0.1)
        #expect(feed(&alone, 0.1, 0.1).contains { $0.0 == .began })
        #expect(!feed(&over, 0.1, 0.1, over: 0.1).contains { $0.0 == .began })
        #expect(feed(&over, 0.1, 0.1, over: 0.1).contains { $0.0 == .began })
    }

    @Test func claudesOwnVoiceRaisesTheBar() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3, over: 0.1)
        #expect(feed(&t, 0.03, 0.3, over: 0.1).contains { $0.0 == .began })
        t.wasEcho()
        #expect(!t.isTalking)
        // The same sound again is known to be Claude's. A person is far louder than what is left of it.
        #expect(!t.isLoud(0.03, over: 0.1))
        #expect(t.isLoud(0.2, over: 0.1))
        #expect(t.isLoud(0.03))  // and once Claude is quiet, a soft voice counts again
        #expect(!feed(&t, 0.03, 0.5, over: 0.1).contains { $0.0 == .began })
    }

    @Test func aFanIsNotAVoiceButAVoiceOverItIs() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        // It is given up on before the recogniser is ever asked, which can make "okay" out of a hum.
        let start = feed(&t, 0.02, 2)
        #expect(start.map(\.0) == [.began, .nothing])
        #expect((start.last?.1 ?? 9) < 0.3 + 0.45)
        #expect(feed(&t, 0.02, 8).isEmpty)
        #expect(feed(&t, 0.2, 0.3).contains { $0.0 == .began })
    }

    @Test func aVoiceIsNeverTakenForAFan() {
        var t = TurnTaker()
        feed(&t, 0.001, 0.3)
        let events = feed(&t, 0.1, 2, words: "Open Notes and write down that the meeting moved")
        #expect(events.first?.0 == .began && !events.contains { $0.0 == .nothing })
        // Once there are words, even a long even "aaand" does not lose them.
        for _ in 0..<40 { #expect(t.hear(0.1, for: 0.02).allSatisfy { $0 == .glance }) }
        #expect(t.isTalking)
    }

    @Test(arguments: [
        ("Open Notes.", Completeness.finished), ("Yes.", .finished), ("What is that?", .finished), ("Stop.", .finished),
        ("Open Notes and", .unfinished), ("Open Notes and.", .unfinished), ("Find the email from Dana and then.", .unfinished),
        ("I want you to.", .unfinished), ("Search the web for.", .unfinished), ("Open the calendar,", .unfinished), ("Use Notes instead of", .unfinished),
        ("Open", .unsure), ("Click on that.", .unsure), ("Put it in.", .unsure),
        // How a trailing "and" is often heard.
        ("Open Notesand.", .unsure), ("Open the calendar end.", .unsure), ("Send an email to Dana Rand.", .unsure), ("Can you open Notes, Anne?", .finished),
    ])
    func wordsSayWhetherASentenceIsFinished(_ text: String, _ expected: Completeness) {
        #expect(Completeness.of(text) == expected, "\(text)")
    }
}

@Suite struct Remarks {
    @Test(arguments: [
        ("Stop.", Remark.stop), ("Stop!", .stop), ("Hey Claude, stop.", .stop), ("Um, stop", .stop), ("Never mind.", .stop), ("Cancel that.", .stop),
        ("Hold on.", .wait), ("Wait, wait.", .wait), ("Hang on a second.", .wait), ("One sec, Claude.", .wait),
        ("Be quiet.", .quiet), ("Stop talking.", .quiet), ("Goodbye.", .goodbye), ("End voice mode.", .goodbye),
        ("Um.", .nothing), ("", .nothing),
        // Sentences that only contain those words are for Claude.
        ("Stop the music in Spotify.", .request), ("Wait for the page to load.", .request), ("Open Notes.", .request), ("Quiet the notifications.", .request),
    ])
    func theFewWordsThatWorkAtOnce(_ text: String, _ expected: Remark) {
        #expect(Remark.of(text, busy: true) == expected, "\(text)")
        #expect(Remark.of(text, busy: false) == expected, "\(text)")
    }

    @Test func okayIsANodToABusyClaudeAndAnAnswerToAQuestion() {
        for nod in ["Okay.", "Mm-hmm.", "Yeah.", "Got it.", "Nice.", "Go on.", "Mm-hmm. Okay.", "Yeah, okay, cool."] {
            #expect(Remark.of(nod, busy: true) == .nod, "\(nod)")
            #expect(Remark.of(nod, busy: false, answering: true) == .request, "\(nod)")
            #expect(Remark.of(nod, busy: true, asked: true) == .request, "\(nod)")
        }
    }

    @Test func aNodThatTurnsIntoASentenceIsNotANod() {
        for text in ["Okay, stop.", "Yeah, but use Notes instead.", "Okay, now open the calendar.", "No."] {
            #expect(Remark.of(text, busy: true) != .nod, "\(text)")
        }
        #expect(TurnTaker().patience(for: "Mm-hmm.") == TurnTaker.Timing().finished)
        #expect(TurnTaker().patience(for: "Um.") > 1)  // someone looking for words
    }

    @Test func aHumIsANodHoweverItIsSpelled() {
        for hum in ["MM Han.", "Mhm.", "Uh huh.", "Mm."] { #expect(Remark.of(hum, busy: true) == .nod, "\(hum)") }
        // To a Claude that is waiting, only the ones that mean yes are an answer.
        for hum in ["MM Han.", "Mm.", "Hmm.", "Uh.", "Mhm.", "Mhm. Mhm."] { #expect(Remark.of(hum, busy: false) == .nothing, "\(hum)") }
        #expect(Remark.of("Mhm.", busy: false, answering: true) == .request)
        #expect(Remark.of("Uh huh.", busy: false, asked: true) == .request)
        #expect(Remark.of("Mm.", busy: false, answering: true) == .nothing)
    }

    @Test func aFewUnclearWordsAreNeverARequest() {
        for text in ["And then Han.", "Okay.", "Go ahead.", "Open Mail.", "Goodbye."] {
            #expect(Remark.of(text, busy: true, unclear: true) == .nod, "\(text)")
            #expect(Remark.of(text, busy: false, unclear: true) == .nothing, "\(text)")
            #expect(Remark.of(text, busy: true, asked: true, unclear: true) == .nod, "\(text)")  // least of all a yes to a question
        }
        // Stopping for nothing does no harm, so these still count.
        #expect(Remark.of("Stop.", busy: true, unclear: true) == .stop)
        #expect(Remark.of("Hold on.", busy: false, unclear: true) == .wait)
        #expect(Remark.of("Be quiet.", busy: true, unclear: true) == .quiet)
        // A whole sentence goes to Claude, which can ask what was meant.
        #expect(Remark.of("Put the thing in the other one", busy: true, unclear: true) == .request)
        // "Uh huh" is never clear, and after a question from Claude it is still an answer.
        #expect(Remark.of("Uh huh.", busy: false, answering: true, unclear: true) == .request)
        #expect(Remark.isYesHum("Mm-hmm.") && Remark.isYesHum("Uh huh") && !Remark.isYesHum("Yes") && !Remark.isYesHum("Hmm"))
    }

    @Test func someSingleWordsAskForTheFloor() {
        for word in ["Actually", "No.", "Hey Claude", "Sorry,"] { #expect(Remark.interrupts(word), "\(word)") }
        for word in ["Oh", "But", "Monday", "Sure", ""] { #expect(!Remark.interrupts(word), "\(word)") }
    }
}

@Suite struct Echoes {
    let said = Remark.words("Sure. On Monday you have the dentist at nine, then a team meeting at eleven")

    @Test func claudesOwnWordsComingBackAreEcho() {
        #expect(Echo.isEcho("On Monday you have the dentist", said: said))
        #expect(Echo.isEcho("Monday you had the dentist at nine", said: said))  // one word misheard
        #expect(Echo.isEcho("Not send.", said: ["not", "sent"]))               // an ending misheard
        #expect(Echo.isEcho("go ahead", said: Remark.words("I will go ahead and send it")))
    }

    @Test func someoneElsesWordsAreNot() {
        #expect(!Echo.isEcho("Actually, what about Tuesday?", said: said))
        #expect(!Echo.isEcho("Go ahead", said: said))
        #expect(!Echo.isEcho("On Monday", said: []))
        #expect(!Echo.isEcho("", said: said))
    }

    @Test func stopAlwaysCountsEvenIfClaudeJustSaidIt() {
        #expect(!Echo.isEcho("Stop.", said: ["i", "will", "stop"]))
        #expect(!Echo.isEcho("Hold on.", said: ["hold", "on"]))
    }

    @Test func countsTheWordsThatAreTheirOwn() {
        #expect(Echo.ownWords("Dentist. Actually, what about", said: said) == 3)
        #expect(Echo.ownWords("You have the dentist", said: said) == 0)
        #expect(Echo.ownWords("Open Notes", said: []) == 2)
    }
}

@Suite struct SayingReplies {
    @Test func piecesComeOutSentenceBySentenceWhileTheReplyIsWritten() {
        var c = SpeechChunker()
        #expect(c.add("Sure. I'll op") == ["Sure."])
        #expect(c.add("en Notes now.") == [])  // the full stop may still be "3.5" or "example.com"
        #expect(c.add(" Then") == ["I'll open Notes now."])
        #expect(c.finish() == "Then")
        #expect(c.finish() == nil)
    }

    @Test func numbersLinksAndTitlesAreNotSentenceEnds() {
        var c = SpeechChunker()
        #expect(c.add("It costs 3.50 dollars at example.com today. Ask Dr. Lee about it. ") == ["It costs 3.50 dollars at example.com today.", "Ask Dr. Lee about it."])
    }

    @Test func theFirstPieceMayEndAtACommaToGetAVoiceOutSooner() {
        var c = SpeechChunker()
        #expect(c.add("Okay, I'm opening the browser now, and then I'll look for the page, which") == ["Okay, I'm opening the browser now,"])
        #expect(c.add(" may take a moment, so bear with me") == [])
        #expect(c.finish() == "and then I'll look for the page, which may take a moment, so bear with me")
    }

    @Test func aLineBreakEndsAPieceAndNobodyHasToSayAnEndlessOne() {
        var c = SpeechChunker()
        #expect(c.add("First line\nSecond") == ["First line"])
        var long = SpeechChunker()
        let pieces = long.add(String(repeating: "word ", count: 80))
        #expect(!pieces.isEmpty && pieces.allSatisfy { $0.count <= SpeechChunker.longest })
    }

    @Test func whatLooksFineAndSoundsTerribleIsLeftOut() {
        #expect(SpokenText.clean("**Done.** See [the page](https://example.com/x).") == "Done. See the page.")
        #expect(SpokenText.clean("Open https://www.apple.com/mac/ now") == "Open apple.com now")
        #expect(SpokenText.clean("## Heading") == "Heading")
        #expect(SpokenText.clean("- First item") == "First item")
        #expect(SpokenText.clean("Choose File > Save") == "Choose File, then Save")
        #expect(SpokenText.clean("Press ⌘S") == "Press Command S")
        #expect(SpokenText.clean("✅ Done 🎉") == "Done")
        #expect(SpokenText.clean("🎉") == "")
        #expect(SpokenText.clean("---") == "")
        #expect(SpokenText.clean("`ls`  and\n\n`pwd`") == "ls and pwd")
    }
}

@Suite struct ClaudesVoice {
    /// A thousand samples a second, so a sample is a millisecond.
    private func track(_ words: Int = 3, each: Int = 100) -> SpeechTrack {
        let t = SpeechTrack(rate: 1000)
        let text = ["one", "two", "three", "four", "five", "six"].prefix(words).joined(separator: " ")
        var marks: [SpeechTrack.Mark] = [], characters = 0
        for (i, w) in text.split(separator: " ").enumerated() {
            characters += w.count + (i > 0 ? 1 : 0)
            marks.append(.init(sample: (i + 1) * each, characters: characters))
        }
        t.add(.init(text: text, samples: [Float](repeating: 0.5, count: words * each), marks: marks))
        return t
    }
    @discardableResult private func play(_ t: SpeechTrack, _ count: Int) -> [Float] {
        var out = [Float](repeating: 9, count: count)
        out.withUnsafeMutableBufferPointer { t.render(into: $0) }
        return out
    }

    @Test func knowsWhatHasBeenHeard() {
        let t = track()
        #expect(t.isTalking && t.heard == "")
        play(t, 150)
        #expect(t.heard == "one")
        #expect(t.said == "one two")  // the word being said has left the loudspeaker too
        play(t, 100)
        #expect(t.heard == "one two")
        let quiet = Events()
        t.onQuiet = { quiet.add(.newLine) }
        play(t, 200)
        #expect(!t.isTalking && t.heard == "one two three" && t.secondsLeft == 0)
        #expect(quiet.all.count == 1)
        #expect(play(t, 20).allSatisfy { $0 == 0 })
        t.startReply()
        #expect(t.heard == "")
    }

    @Test func comesInGentlyAndPlaysAtFullVoice() {
        let t = track()
        let out = play(t, 300)
        #expect(out[0] < 0.2 && out[60] < 0.5)
        #expect(out[200] == 0.5)
    }

    @Test func aCutFadesOutFastAndSaysWhatHadBeenHeard() {
        let t = track()
        play(t, 250)
        #expect(t.cut() == "one two")
        #expect(!t.isTalking)
        #expect(t.cut() == nil)
        let out = play(t, 100)
        #expect(out[0] > 0.4)                               // no click
        #expect(out[60...].allSatisfy { $0 == 0 })          // silent within 0.06 s
        #expect(t.secondsLeft == 0)
    }

    @Test func aNewSentenceAfterACutStartsClean() {
        let t = track()
        play(t, 150)
        t.cut()
        t.add(.init(text: "Tuesday is free.", samples: [Float](repeating: 0.5, count: 200)))
        #expect(t.isTalking)
        play(t, 300)
        #expect(t.heard.hasSuffix("Tuesday is free.") && !t.heard.contains("two"))
    }

    @Test func isLoweredWhileSomeoneElseStartsTalkingAndRaisedAgain() {
        let t = track(6)
        play(t, 200)
        t.duck(true)
        #expect(abs((play(t, 100).last ?? 0) - 0.5 * SpeechTrack.ducked) < 0.001)
        t.duck(false)
        #expect(play(t, 100).last == 0.5)
        #expect(t.isTalking)
    }

    @Test func aHoldKeepsItsPlaceAndGoesBackAFewWords() {
        let t = track(6, each: 500)
        play(t, 1700)
        #expect(t.hold() == "one two three")
        #expect(!t.isTalking && t.isHeld)
        #expect(play(t, 300)[60...].allSatisfy { $0 == 0 })
        let left = t.secondsLeft
        play(t, 500)
        #expect(t.secondsLeft == left)  // it waits; it does not play on in silence
        t.resume()
        #expect(t.isTalking && !t.isHeld)
        #expect(t.heard == "one")       // back to the word that ended 0.8 s before the hold, so the sentence makes sense
        #expect(play(t, 300).last == 0.5)
    }

    @Test func aCutDuringAHoldEndsIt() {
        let t = track(6, each: 500)
        play(t, 700)
        t.hold()
        play(t, 100)
        #expect(t.cut() == "one")
        play(t, 10)
        #expect(!t.isHeld && !t.isTalking && t.secondsLeft == 0)
        t.duck(true)
        t.add(.init(text: "Next.", samples: [Float](repeating: 0.5, count: 300)))
        #expect(abs((play(t, 250).last ?? 0) - 0.5 * SpeechTrack.ducked) < 0.001)  // still lowered: someone is talking
    }
}

@Suite struct SpokenConversations {
    @Test func claudeIsToldHowAMessageArrived() async throws {
        #expect(Manner.typed.wrap("Hi") == "The person says: Hi")
        #expect(Manner.spoken().wrap("Hi") == "The person says, out loud: Hi")
        let cut = Manner.spoken(cutOff: "Sure. On Monday you have").wrap("What about Tuesday?")
        #expect(cut == "The person cut in while you were speaking. They had heard up to “…Sure. On Monday you have”. They say, out loud: What about Tuesday?")
        #expect(Manner.spoken(cutOff: "").wrap("Wait").contains("They had heard nothing yet."))
        #expect(Manner.spoken(cutOff: String(repeating: "x", count: 500)).wrap("Hi").count < 300)

        let claude = C([C.reply([C.text("Hello.")])])
        let f = Flight(client: claude, cockpit: FakeMac()) { _ in }
        await f.submit("Tidy my notes", .spoken())
        await f.waitUntilIdle()
        try #require(claude.requests.count == 1)
        #expect(claude.requests[0].body["messages"]?.array?.last?["content"]?.array?.last?["text"] == "The person says, out loud: Tidy my notes")
    }

    @Test func thePromptExplainsSpeakingAndOnlyModelsThatWriteNotesAreAskedForThem() {
        for m in ClaudeModel.allCases {
            var c = FlightConfig()
            c.model = m
            let r = ModelRequest.build(config: c, messages: [])
            #expect(r.body["thinking"]?["type"] == "adaptive")
            #expect((r.body["thinking"]?["display"] == "updates") == m.writesNotes)
            #expect(r.betas.contains("thinking-display-updates-2026-08-18") == m.writesNotes)
            #expect(String(decoding: try! r.body.encoded(), as: UTF8.self).contains("out loud"))
        }
        #expect(!ClaudeModel.haiku.writesNotes)
    }

    @Test func notesBetweenStepsAreSaidLikeAnyOtherWords() async throws {
        let note: C.Block = (["type": "thinking", "thinking": "", "signature": ""],
                             [["type": "thinking_delta", "thinking": "The browser is open. "], ["type": "thinking_delta", "thinking": "Looking for the page now."],
                              ["type": "signature_delta", "signature": "sig"]])
        let hidden: C.Block = (["type": "thinking", "thinking": "", "signature": ""],
                               [["type": "thinking_delta", "thinking": ""], ["type": "thinking_delta", "thinking": .string(MessageAssembler.cutShort)], ["type": "signature_delta", "signature": "sig"]])
        let claude = C([C.reply([note, hidden, C.computer("a", "left_click", ["coordinate": [1, 1]])]), C.reply([C.text("Done.")])])
        let mac = FakeMac(), e = Events()
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.submit("Find the page")
        await f.waitUntilIdle()
        // A note ends with a line break, so the next words do not run into it.
        #expect(e.said == "The browser is open. Looking for the page now.\nDone.\n", "\(e.said.debugDescription)")
        #expect(mac.log.contains("leftx1@1,1"))
        #expect(historyProblem(claude.requests[1].body["messages"]!.array!) == nil)
    }

    @Test func nothingMoreIsSaidFromAReplyThatWasInterrupted() async throws {
        let old: [C.Step] = [C.start,
                             .event(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
                             .event(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Old one. "]]),
                             .pause(.milliseconds(300)),
                             .event(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Old two."]]),
                             .event(["type": "content_block_stop", "index": 0])] + C.end("end_turn")
        let claude = C([old, C.reply([C.text("New answer.")])])
        let e = Events()
        let f = Flight(client: claude, cockpit: FakeMac()) { e.add($0) }
        await f.submit("First")
        let deadline = ContinuousClock.now + .seconds(2)
        while !e.said.contains("Old one."), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await f.submit("Second", .spoken(cutOff: "Old"))
        await f.waitUntilIdle()
        let after = e.all.drop { $0 != .started("Second") }
        #expect(!after.isEmpty)
        #expect(!after.contains(.say("Old two.")))
        #expect(after.contains(.say("New answer.")))
        #expect(claude.requests.last?.body["messages"]?.array?.last?["content"]?.array?.last?["text"]?.string?.hasPrefix("The person cut in while you were speaking.") == true)
    }

    @Test func noNewStepStartsWhileSomeoneIsTalking() async throws {
        let claude = C([C.reply([C.computer("a", "left_click", ["coordinate": [1, 1]])]), C.reply([C.text("Done.")])])
        let mac = FakeMac()
        let f = Flight(client: claude, cockpit: mac) { _ in }
        await f.hold(true)
        await f.submit("Click it")
        try await Task.sleep(for: .milliseconds(400))
        #expect(!mac.log.contains("leftx1@1,1"))
        await f.hold(false)
        await f.waitUntilIdle()
        #expect(mac.log.contains("leftx1@1,1"))
    }

    @Test func aHoldKeepsAnInstantStepWaitingToo() async throws {
        let claude = C([]), mac = FakeMac(), e = Events()
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.hold(true)
        await f.submit("Scroll down.", .spoken())
        try await Task.sleep(for: .milliseconds(400))
        #expect(!mac.log.contains { $0.hasPrefix("scroll") })
        await f.hold(false)
        await f.waitUntilIdle()
        #expect(mac.log.contains { $0.hasPrefix("scroll") })
        #expect(e.ending == .finished("Scrolled down.") && claude.requests.isEmpty)
    }

    @Test func claudeIsToldWhenAnInstantCommandCutItOff() async throws {
        let claude = C([C.reply([C.text("On Monday you have the dentist at nine.")]), C.reply([C.text("Further down.")])]), mac = FakeMac()
        let f = Flight(client: claude, cockpit: mac) { _ in }
        for (text, how) in [("What is on Monday?", Manner.spoken()), ("Scroll down.", .spoken(cutOff: "On Monday you")), ("Where am I?", .spoken())] {
            await f.submit(text, how)
            await f.waitUntilIdle()
        }
        try #require(claude.requests.count == 2)
        let said = (claude.requests[1].body["messages"]?.array?.last?["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
        #expect(said.contains("They had heard up to “…On Monday you”. They say, out loud: Scroll down. (Scrolled down.)"))
        #expect(said.hasSuffix("The person says, out loud: Where am I?"))
    }

    @Test func someoneWhoCutsInIsAnsweredFirstAndSoon() async throws {
        for how in [Manner.spoken(), .typed] {
            let claude = C([C.reply([C.computer("a", "left_click", ["coordinate": [1, 1]]), C.computer("b", "wait", ["duration": 20])]), C.reply([C.text("Okay.")])])
            let mac = FakeMac(), f = Flight(client: claude, cockpit: mac) { _ in }
            Task { await f.submit("Click it", how) }
            while !mac.log.contains("leftx1@1,1") { try await Task.sleep(for: .milliseconds(5)) }
            await f.submit("Use Reminders", how)
            await f.waitUntilIdle()
            try #require(claude.requests.count == 2)
            let said = (claude.requests[1].body["messages"]?.array?.last?["content"]?.array ?? []).compactMap { $0["text"]?.string }
            #expect((said.last == Manner.answerFirst) == (how != .typed) && mac.log.contains("hurry"))
            let first = String(decoding: try claude.requests[0].body["messages"]!.encoded(), as: UTF8.self)
            #expect(!first.contains(Manner.answerFirst))
        }
    }

    @Test func openingWhatTheMacDoesNotKnowKeepsHowItWasSaid() async throws {
        let claude = C([C.reply([C.text("I opened it.")])]), mac = FakeMac()
        mac.failOn = "open:Flurble"
        let f = Flight(client: claude, cockpit: mac) { _ in }
        await f.submit("Open Flurble.", .spoken())
        await f.waitUntilIdle()
        try #require(claude.requests.count == 1)
        let said = (claude.requests[0].body["messages"]?.array?.last?["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
        #expect(said.hasSuffix("The person says, out loud: Open Flurble."))
    }

    @Test func stopWorksDuringAHold() async throws {
        let claude = C([C.reply([C.computer("a", "left_click", ["coordinate": [1, 1]])])])
        let mac = FakeMac(), e = Events()
        let f = Flight(client: claude, cockpit: mac) { e.add($0) }
        await f.hold(true)
        await f.submit("Click it")
        try await Task.sleep(for: .milliseconds(300))
        await f.stop()
        await f.waitUntilIdle()
        #expect(!mac.log.contains("leftx1@1,1"))
        #expect(e.ending == .stopped)
    }
}
