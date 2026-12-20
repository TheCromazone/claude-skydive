import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveMac

/// A room with a loudspeaker and a microphone, run by the test: time passes only when it says so.
private final class FakeSound: SoundDevice, @unchecked Sendable {
    private let lock = NSLock()
    var cancelsEcho = true
    /// How much of Claude's voice the microphone picks up.
    var echo: Float = 0
    var startError: (any Error)?
    private var track: SpeechTrack?
    private var hear: (@Sendable ([Float]) -> Void)?
    private var lost: (@Sendable (String) -> Void)?
    private var _stopped = false
    var stopped: Bool { lock.withLock { _stopped } }

    func start(playing track: SpeechTrack, hear: @escaping @Sendable ([Float]) -> Void, lost: @escaping @Sendable (String) -> Void) async throws {
        if let startError { throw startError }
        lock.withLock { (self.track, self.hear, self.lost) = (track, hear, lost) }
    }
    func stop() { lock.withLock { (_stopped, hear) = (true, nil) } }
    func unplug(_ why: String) { lock.withLock { lost }?(why) }
    func say(_ samples: [Float]) { lock.withLock { hear }?(samples) }

    /// `seconds` go by with a person talking at `level`. Fifty times faster than a clock.
    /// From 0.05 up it is a voice, which rises and falls with its syllables. Below that it is as even as a fan.
    func room(_ level: Float, _ seconds: Double) async {
        for i in 0..<Int((seconds / 0.02).rounded()) {
            let level = level >= 0.05 && i % 8 >= 5 ? level * 0.2 : level
            let (track, hear) = lock.withLock { (self.track, self.hear) }
            var out = [Float](repeating: 0, count: Int(VoiceLine.voiceRate * 0.02))
            out.withUnsafeMutableBufferPointer { track?.render(into: $0) }
            let claude = (out.reduce(0) { $0 + $1 * $1 } / Float(out.count)).squareRoot()
            hear?([Float](repeating: level + claude * echo, count: Int(VoiceLine.rate * 0.02)))
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class FakeReader: SpeechReader, @unchecked Sendable {
    private let lock = NSLock()
    private var _words = "", _confidence = 1.0
    private var _from: (@Sendable () -> String)?
    /// What the microphone's sound reads as.
    var words: String { get { lock.withLock { _words } } set { lock.withLock { (_words, _from, _confidence) = (newValue, nil, 1) } } }
    /// How sure it is. Set after `words`.
    var confidence: Double { get { lock.withLock { _confidence } } set { lock.withLock { _confidence = newValue } } }
    func reads(_ from: @escaping @Sendable () -> String) { lock.withLock { _from = from } }
    var error: (any Error)?
    func prepare() async throws { if let error { throw error } }
    func read(_ samples: [Float]) async -> Reading {
        let (words, from, confidence) = lock.withLock { (_words, _from, _confidence) }
        return Reading(from?() ?? words, confidence: confidence)
    }
}

/// Five words a second, each louder at its start, as syllables are.
private struct FakeVoice: SpeechMaker {
    func prepare() async throws {}
    func speak(_ text: String, rate: Double) -> AsyncStream<SpeechTrack.Clip> {
        AsyncStream { out in
            if let c = make(text, rate: rate) { out.yield(c) }
            out.finish()
        }
    }
    private func make(_ text: String, rate: Double) -> SpeechTrack.Clip? {
        let words = text.split(separator: " "), each = Int(rate * 0.2)
        var marks: [SpeechTrack.Mark] = [], characters = 0
        for (i, w) in words.enumerated() {
            characters += w.count + (i > 0 ? 1 : 0)
            marks.append(.init(sample: (i + 1) * each, characters: characters))
        }
        let samples = (0..<words.count * each).map { Float($0 % each < each * 2 / 3 ? 0.3 : 0.1) }
        return words.isEmpty ? nil : .init(text: text, samples: samples, marks: marks)
    }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [VoiceLine.Event] = []
    func add(_ e: VoiceLine.Event) { if case .level = e { return }; lock.withLock { list.append(e) } }
    var all: [VoiceLine.Event] { lock.withLock { list } }
    var heard: [VoiceLine.Heard] { all.compactMap { if case .heard(let h) = $0 { return h }; return nil } }
    func count(_ e: VoiceLine.Event) -> Int { all.filter { $0 == e }.count }
}

@Suite struct Conversations {
    static let long = "Sure. On Monday you have the dentist at nine, then a team meeting at eleven that runs for an hour."

    private func open(echo: Float = 0, cancelsEcho: Bool = true) async -> (VoiceLine, FakeSound, FakeReader, Log) {
        let sound = FakeSound(), reader = FakeReader(), log = Log()
        (sound.echo, sound.cancelsEcho) = (echo, cancelsEcho)
        let line = VoiceLine(device: sound, reader: reader, maker: FakeVoice()) { log.add($0) }
        await line.start()
        await sound.room(0.001, 0.3)
        return (line, sound, reader, log)
    }
    /// The person says `words`, taking `seconds` over it, and then waits. `sure` is how well the recogniser made it out.
    private func person(_ sound: FakeSound, _ reader: FakeReader, says words: String, sure: Double = 0.95, for seconds: Double = 1, then quiet: Double = 1) async {
        reader.words = words
        reader.confidence = sure
        await sound.room(0.1, seconds)
        await sound.room(0.001, quiet)
    }

    @Test func aSpokenSentenceBecomesATurn() async {
        let (line, sound, reader, log) = await open()
        #expect(log.all == [.ready, .canTalkOver(true)])
        await person(sound, reader, says: "Open Notes.")
        #expect(log.all.contains(.hearing("Open Notes.")))
        #expect(log.heard == [.init(text: "Open Notes.", remark: .request)])
        await sound.room(0.001, 2)
        #expect(log.heard.count == 1)  // and the silence after it is not another one
        await line.stop()
        #expect(sound.stopped)
    }

    @Test func claudeSaysWhatItIsTold() async {
        let (line, sound, _, log) = await open()
        line.tell(.say("Okay."))
        line.tell(.say("Opening Notes now."))
        await sound.room(0.001, 2.5)
        #expect(line.track.heard == "Okay. Opening Notes now.")
        #expect(log.all == [.ready, .canTalkOver(true), .talking(true), .talking(false)])
        #expect(await line.isQuiet)
    }

    @Test func talkingOverClaudeSilencesItAndSaysWhatHadBeenHeard() async throws {
        let (line, sound, reader, log) = await open()
        line.tell(.say(Self.long))
        await sound.room(0.001, 1.5)
        #expect(log.all.last == .talking(true))
        await person(sound, reader, says: "Actually, what about Tuesday?", for: 1.2)
        let h = try #require(log.heard.first)
        #expect(h.text == "Actually, what about Tuesday?" && h.remark == .request && !h.mayBeEcho)
        let cut = try #require(h.cutOff)
        #expect(Self.long.hasPrefix(cut) && cut.hasPrefix("Sure. On Monday") && cut.count < 60, "\(cut)")
        // Claude fell silent when their words were read, not only when they had finished.
        let order = log.all
        let cutIn = try #require(order.firstIndex(of: .cutIn)), silent = try #require(order.firstIndex(of: .talking(false)))
        let firstWords = try #require(order.firstIndex { if case .hearing = $0 { return true }; return false })
        #expect(silent < cutIn && cutIn < firstWords && firstWords < order.count - 1)
        await sound.room(0.001, 4)
        #expect(!line.track.isTalking && line.track.heard == cut)  // and it does not pick the sentence up again
        #expect(log.count(.talking(true)) == 1)
    }

    @Test func aNodDoesNotInterrupt() async {
        let (line, sound, reader, log) = await open()
        line.tell(.say(Self.long))
        await sound.room(0.001, 1)
        await person(sound, reader, says: "Mm-hmm.", for: 0.4)
        await person(sound, reader, says: "Okay.", for: 0.4, then: 4)
        #expect(log.heard.isEmpty && !log.all.contains(.cutIn))
        #expect(log.count(.nothing) == 2)
        #expect(line.track.heard == Self.long)
        #expect(log.count(.talking(true)) == 1 && log.all.last == .talking(false))
    }

    @Test func aHumThatReadsAsWordsDoesNotInterruptEither() async {
        // "Mm-hmm" is often read as something like this. The recogniser is not sure of it, and that is what gives it away.
        let (line, sound, reader, log) = await open()
        line.tell(.say(Self.long))
        await sound.room(0.001, 1)
        await person(sound, reader, says: "And then Han.", sure: 0.35, for: 0.6, then: 4.5)
        #expect(log.heard.isEmpty && !log.all.contains(.cutIn) && line.track.heard == Self.long)
        // A hum over Claude's voice is not worth a word.
        #expect(log.count(.missed) == 0)
        // Out of nowhere it is not a request either, but the person is told it wasn't caught.
        await person(sound, reader, says: "And then Han.", sure: 0.35, for: 0.6)
        #expect(log.heard.isEmpty && log.count(.missed) == 1)
        // The same words said clearly are. So is a whole unclear sentence: Claude can ask what was meant.
        await person(sound, reader, says: "And then Han.", for: 0.6)
        await person(sound, reader, says: "Put the thing in the other one.", sure: 0.4)
        #expect(log.heard.map(\.text) == ["And then Han.", "Put the thing in the other one."])
    }

    @Test func anUnclearStopStillStops() async throws {
        let (line, sound, reader, log) = await open()
        line.tell(.say(Self.long))
        await sound.room(0.001, 1)
        await person(sound, reader, says: "Stop.", sure: 0.3, for: 0.4, then: 0.6)
        #expect(log.heard.first?.remark == .stop && !line.track.isTalking)
    }

    @Test func okayAfterClaudeHasFinishedIsAnAnswer() async {
        let (line, sound, reader, log) = await open()
        line.tell(.say("Shall I use Notes instead?"))
        await sound.room(0.001, 2)
        await person(sound, reader, says: "Okay.", for: 0.4)
        #expect(log.heard == [.init(text: "Okay.", remark: .request)])
        // While Claude is busy with the Mac, the same word is a nod.
        line.tell(.expect(busy: true, asked: false))
        await person(sound, reader, says: "Okay.", for: 0.4)
        #expect(log.heard.count == 1)
        // Unless Claude is waiting for a yes or no.
        line.tell(.expect(busy: true, asked: true))
        await person(sound, reader, says: "Okay.", for: 0.4)
        #expect(log.heard.count == 2)
    }

    @Test func stopWorksOverClaudeAndFast() async throws {
        let (line, sound, reader, log) = await open()
        line.tell(.say(Self.long))
        await sound.room(0.001, 1)
        await person(sound, reader, says: "Stop.", for: 0.4, then: 0.5)
        let h = try #require(log.heard.first)
        #expect(h.remark == .stop && h.cutOff?.hasPrefix("Sure.") == true)
        #expect(!line.track.isTalking)
    }

    @Test func claudesOwnVoiceInTheMicrophoneIsNotAPerson() async {
        // No echo cancelling to speak of: half of Claude's voice comes straight back, and reads as what it is saying.
        let (line, sound, reader, log) = await open(echo: 0.5)
        reader.reads { [track = line.track] in track.said }
        line.tell(.say(Self.long))
        await sound.room(0.001, 6)
        #expect(log.heard.isEmpty && !log.all.contains(.cutIn))
        #expect(line.track.heard == Self.long)
        #expect(log.count(.nothing) <= 2)  // it learns how loud its own voice comes back, and stops looking
        // A person is still heard afterwards, and is not taken for an echo.
        await person(sound, reader, says: "Thanks, that is all I needed.")
        #expect(log.heard == [.init(text: "Thanks, that is all I needed.", remark: .request)])
    }

    @Test func itsOwnWordsAreNeverPermission() async throws {
        // Echo too faint to learn from, but a recogniser that still makes out the words.
        let (line, sound, reader, log) = await open()
        line.tell(.say("I will go ahead and send it."))
        await sound.room(0.001, 0.5)
        reader.reads { "Go ahead." }
        await sound.room(0.1, 0.5)
        await sound.room(0.001, 3)
        // Either it is dropped as an echo, or it is passed on marked as one. It is never a clean "go ahead".
        #expect(log.heard.allSatisfy { $0.mayBeEcho })
        _ = line
    }

    @Test func withoutEchoCancellingItListensOnlyWhenItIsNotTalking() async {
        let (line, sound, reader, log) = await open(echo: 0.5, cancelsEcho: false)
        #expect(log.all == [.ready, .canTalkOver(false)])
        line.tell(.say(Self.long))
        await sound.room(0.001, 1)
        await person(sound, reader, says: "Open Notes.", for: 1, then: 4)
        #expect(log.heard.isEmpty && !log.all.contains(.cutIn))
        #expect(line.track.heard == Self.long)
        await person(sound, reader, says: "Open Notes.")
        #expect(log.heard == [.init(text: "Open Notes.", remark: .request)])
    }

    @Test func mutedMeansNothingIsHeard() async {
        let (line, sound, reader, log) = await open()
        line.tell(.mute(true))
        await sound.room(0.001, 0.2)
        await person(sound, reader, says: "Open Notes.")
        #expect(log.heard.isEmpty && !log.all.contains { if case .hearing = $0 { return true }; return false })
        line.tell(.mute(false))
        await sound.room(0.001, 0.2)
        await person(sound, reader, says: "Open Notes.")
        #expect(log.heard.count == 1)
    }

    @Test func mutingInTheMiddleOfASentenceDropsIt() async {
        let (line, sound, reader, log) = await open()
        reader.words = "Open Notes and"
        await sound.room(0.1, 0.8)
        line.tell(.mute(true))
        await sound.room(0.1, 0.5)
        await sound.room(0.001, 3)
        #expect(log.heard.isEmpty && log.all.last == .nothing)
    }

    @Test func nothingNewIsSaidWhileThePersonHasTheFloor() async {
        let (line, sound, reader, log) = await open()
        reader.words = "Open Notes and then"
        await sound.room(0.1, 1)
        line.tell(.say("The page is open."))  // a note from work that is still going on
        await sound.room(0.1, 1)
        #expect(!line.track.isTalking && !log.all.contains(.talking(true)))
        reader.words = "Open Notes and then write down the date."
        await sound.room(0.1, 0.5)
        await sound.room(0.001, 2)
        #expect(log.heard.count == 1 && log.heard.first?.cutOff != nil)  // Claude is told it was cut off before it could say it
        #expect(!log.all.contains(.talking(true)))
    }

    @Test func oldNotesAreLeftOutWhenTheVoiceIsFarBehind() async {
        let (line, sound, _, _) = await open()
        line.tell(.newNote)
        line.tell(.say(Self.long))
        await sound.room(0.001, 0.5)
        line.tell(.newNote)
        for i in 1...4 { line.tell(.say("Old step \(i) is done and the next one is starting now.")) }
        line.tell(.newNote)  // more than six seconds are waiting, so what was not started is dropped
        line.tell(.say("All done."))
        await sound.room(0.001, 12)
        #expect(line.track.heard.hasSuffix("All done."))
        #expect(!line.track.heard.contains("Old step 4"))
        #expect(line.track.heard.hasPrefix(Self.long))  // what was being said is finished
    }

    @Test func aStartThatFailsSaysWhyAndLetsGo() async {
        let sound = FakeSound(), log = Log()
        sound.startError = ActionError.failed("No microphone was found.")
        let line = VoiceLine(device: sound, reader: FakeReader(), maker: FakeVoice()) { log.add($0) }
        await line.start()
        #expect(log.all == [.failed("No microphone was found.")])
        #expect(sound.stopped)

        let reader = FakeReader(), log2 = Log()
        reader.error = ActionError.failed("Speech recognition isn’t available.")
        let line2 = VoiceLine(device: FakeSound(), reader: reader, maker: FakeVoice()) { log2.add($0) }
        await line2.start()
        #expect(log2.all == [.failed("Speech recognition isn’t available.")])
    }

    @Test func soundIsListenedToTheSameWhateverSizeItComesIn() async {
        // Some microphones hand over a tenth of a second at a time, some a hundredth.
        let sound = FakeSound(), reader = FakeReader(), log = Log()
        let line = VoiceLine(device: sound, reader: reader, maker: FakeVoice()) { log.add($0) }
        await line.start()
        reader.words = "Open Notes."
        for size in [1600, 160, 517] {
            var voice: [Float] = []
            for i in 0..<100 { voice += [Float](repeating: i < 15 || i >= 65 ? 0.001 : i % 8 >= 5 ? 0.02 : 0.1, count: 320) }
            var from = 0
            while from < voice.count {
                sound.say(Array(voice[from..<min(from + size, voice.count)]))
                from += size
                try? await Task.sleep(for: .milliseconds(1))
            }
            await sound.room(0.001, 0.5)
        }
        #expect(log.heard == [VoiceLine.Heard](repeating: .init(text: "Open Notes.", remark: .request), count: 3))
    }

    @Test func aFanIsNeverReadAsWords() async {
        let (line, sound, reader, log) = await open()
        reader.words = "Okay."  // what a recogniser can make of a hum
        await sound.room(0.03, 4)
        await sound.room(0.001, 1)
        #expect(log.heard.isEmpty && !log.all.contains { if case .hearing = $0 { return true }; return false })
        // "Mm-hmm" out of nowhere is a noise too. After a question from Claude it is an answer.
        await person(sound, reader, says: "Mhm.", for: 0.4)
        #expect(log.heard.isEmpty)
        line.tell(.say("Shall I use Notes instead?"))
        await sound.room(0.001, 2)
        await person(sound, reader, says: "Mhm.", for: 0.4)
        #expect(log.heard == [.init(text: "Mhm.", remark: .request)])
    }

    @Test func aMicrophoneThatGivesNoSoundIsReported() async {
        let sound = FakeSound(), log = Log()
        let line = VoiceLine(device: sound, reader: FakeReader(), maker: FakeVoice()) { log.add($0) }
        await line.start()
        try? await Task.sleep(for: .seconds(VoiceLine.deafAfter + 0.3))
        #expect(log.all.count == 3 && log.all.last.map { if case .failed(let why) = $0 { return why.contains("isn’t giving any sound") }; return false } == true)
        #expect(sound.stopped)
    }

    @Test func aMicrophoneThatGoesAwayEndsTheConversation() async {
        let (line, sound, reader, log) = await open()
        line.tell(.say(Self.long))
        await sound.room(0.001, 1)
        sound.unplug("The microphone was unplugged.")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(log.all.last == .failed("The microphone was unplugged."))
        #expect(sound.stopped && !line.track.isTalking)
        await person(sound, reader, says: "Open Notes.")
        #expect(log.heard.isEmpty)
    }
}
