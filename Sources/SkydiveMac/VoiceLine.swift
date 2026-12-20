import Foundation
import SkydiveCore

/// What a stretch of sound reads as.
public struct Reading: Sendable, Equatable {
    /// "" when there are no words in it.
    public var text: String
    /// How sure the recogniser is of the words, from 0 to 1. A hum, a cough or a far-off voice reads as words it is not sure of.
    public var confidence: Double
    public init(_ text: String = "", confidence: Double = 1) { self.text = text; self.confidence = confidence }
}

/// Turns a stretch of recorded speech into text.
public protocol SpeechReader: Sendable {
    /// Gets everything ready, so the first sentence is not slower than the rest.
    func prepare() async throws
    /// `samples` is mono sound at `VoiceLine.rate`.
    func read(_ samples: [Float]) async -> Reading
}

/// Turns text into Claude's voice.
public protocol SpeechMaker: Sendable {
    func prepare() async throws
    /// The sound, whole or in pieces as it is made. Nothing when there is nothing to say. `rate` is the track's.
    func speak(_ text: String, rate: Double) -> AsyncStream<SpeechTrack.Clip>
}

/// A microphone and a loudspeaker that work at the same time.
public protocol SoundDevice: AnyObject, Sendable {
    /// Whether Claude's voice is taken out of what the microphone hears. Without that, nobody can be heard while Claude talks.
    var cancelsEcho: Bool { get }
    /// `hear` gets mono sound at `VoiceLine.rate`. `lost` is called if the sound stops for good, with the reason in plain words.
    func start(playing track: SpeechTrack, hear: @escaping @Sendable ([Float]) -> Void, lost: @escaping @Sendable (String) -> Void) async throws
    func stop()
}

/// One spoken conversation: it listens and talks at the same time, can be interrupted, and knows what was heard.
///
/// It decides who is talking and when a turn is over. What the words mean for the work is up to whoever receives the events.
public actor VoiceLine {
    public struct Heard: Sendable, Equatable {
        public var text: String
        public var remark: Remark
        /// What they had heard of Claude's words, if they talked over them.
        public var cutOff: String?
        /// Claude had just said these words, so this may be its own voice coming back. Never take it as permission.
        public var mayBeEcho = false
        public init(text: String, remark: Remark, cutOff: String? = nil, mayBeEcho: Bool = false) {
            self.text = text; self.remark = remark; self.cutOff = cutOff; self.mayBeEcho = mayBeEcho
        }
    }
    public enum Event: Sendable, Equatable {
        case ready
        case level(mic: Float, claude: Float)
        /// The words so far. Only a person's, never Claude's own voice coming back.
        case hearing(String)
        /// Someone finished a turn.
        case heard(Heard)
        /// It was a cough, a nod, or Claude's own voice.
        case nothing
        /// A few words that were too unclear to act on. Comes after `nothing`, so the person can be asked to say it again.
        case missed
        /// Someone talked over Claude, and Claude stopped talking.
        case cutIn
        /// Claude's voice started or ended.
        case talking(Bool)
        /// Whether Claude can be talked over. If not, it hears nothing while it talks.
        case canTalkOver(Bool)
        case failed(String)
    }
    /// What the app asks of it. They are carried out in the order given.
    public enum Order: Sendable, Equatable {
        case say(String)
        /// The words after this are a new note or reply. If the voice is far behind, older ones that were not started are left out.
        case newNote
        /// The person said or typed something, so what Claude says next is an answer to it.
        case newAnswer
        case hush
        case mute(Bool)
        /// What a short answer means depends on this: "okay" to a busy Claude is a nod, "okay" to a question is a yes.
        case expect(busy: Bool, asked: Bool)
    }

    static let traces = ProcessInfo.processInfo.environment["SKYDIVE_TRACE"] == "2"
    /// Samples per second for listening. Speech recognition wants exactly this.
    public static let rate = 16_000.0
    public static let voiceRate = 24_000.0
    /// Kept from before the voice was noticed, so the first syllable is not lost.
    static let lead = 0.35
    /// A long speech is read in parts, because it is read again at every pause.
    static let longest = 22.0
    /// Sound is made this far ahead, and notes this old are left out.
    static let ahead = 2.5, tooLate = 6.0
    /// Real words score 0.85 and more with Apple's recogniser, and a hum read as words 0.2 to 0.55.
    static let sure = 0.6
    /// Some Bluetooth microphones start without an error and then deliver nothing. Seconds to wait for the first sound.
    static let deafAfter = 3.0

    private let device: any SoundDevice, reader: any SpeechReader, maker: any SpeechMaker
    private let emit: @Sendable (Event) -> Void
    private nonisolated let orders: AsyncStream<Order>.Continuation
    private var obeying: Task<Void, Never>?
    public nonisolated let track = SpeechTrack(rate: VoiceLine.voiceRate)

    private var taker: TurnTaker
    /// What the microphone heard lately, in the slices it came in. `isEcho` marks one that held nothing louder than what is left of Claude's voice.
    private var sound: [(samples: [Float], isEcho: Bool, isLoud: Bool)] = []
    /// How much of this turn's voice came while Claude was talking, and how much there was.
    private var overlap = 0.0, voiced = 0.0
    private var settled = ""
    /// The recogniser was not sure of the words of this turn.
    private var unclear = false
    /// When the last request ended, and how long the person had been quiet by then. Only for the log.
    private var answerDue: (at: Double, waited: Double)?
    private var reading = false, readAgain = false
    private var turn = 0
    private var startedOverClaude = false
    private var saidBefore = 0
    private var cutOff: String?
    /// Real words were heard in this turn, so Claude keeps quiet until it is over.
    private var hasFloor = false
    private var isMuted = false, isOpen = false
    /// Claude stopped mid-sentence for a voice that may yet turn out to be nothing.
    private var isHolding = false
    /// Claude kept being cut off at its first words, which is what its own echo does. From then on it hears nothing while it talks.
    private var earlyCuts = 0, oneAtATime = false
    private var talkingSince = 0.0
    /// Seconds of sound that have come from the microphone, listened to or not.
    private var time = 0.0
    /// Microphones hand over sound in pieces of any size. It is listened to in pieces of this many samples, a fiftieth of a second.
    static let slice = 320
    private var waiting: [Float] = []
    private var busy = false, asked = false
    private var listening: Task<Void, Never>?
    private var feed: AsyncStream<[Float]>.Continuation?

    private struct Line { var note: Int; var text: String }
    private var toSay: [Line] = []
    private var note = 0, noteBeingSaid = 0
    private var making: Task<Void, Never>?
    private var talk = 0
    private var isTalking = false
    private var quietSince = -10.0
    private var claudeLately: Float = 0

    public init(device: any SoundDevice, reader: any SpeechReader, maker: any SpeechMaker, timing: TurnTaker.Timing = .init(),
                emit: @escaping @Sendable (Event) -> Void) {
        self.device = device; self.reader = reader; self.maker = maker; self.emit = emit
        taker = TurnTaker(timing: timing)
        let (list, orders) = AsyncStream<Order>.makeStream()
        self.orders = orders
        track.onQuiet = { [weak self] in Task { await self?.wentQuiet() } }
        Task { await self.obey(list) }
    }

    // MARK: The line

    public nonisolated func tell(_ o: Order) { orders.yield(o) }

    private func obey(_ list: AsyncStream<Order>) {
        obeying = Task { [weak self] in for await o in list { await self?.follow(o) } }
    }

    private func follow(_ o: Order) {
        switch o {
        case .say(let text): say(text)
        case .newNote:
            note += 1
            if track.secondsLeft + Double(toSay.reduce(0) { $0 + $1.text.count }) / 15 > Self.tooLate { toSay.removeAll { $0.note != noteBeingSaid } }
        case .newAnswer: track.startReply(); note += 1
        case .hush: hush()
        case .mute(let on): mute(on)
        case .expect(let busy, let asked): (self.busy, self.asked) = (busy, asked)
        }
    }

    public func start() async {
        guard !isOpen else { return }
        isOpen = true
        do {
            async let voice: Void = maker.prepare()
            try await reader.prepare()
            try await voice
            guard isOpen else { return }
            let (sounds, feed) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(400))
            self.feed = feed
            try await device.start(playing: track, hear: { feed.yield($0) }, lost: { [weak self] why in Task { await self?.lost(why) } })
            guard isOpen else { return device.stop() }  // closed while it was starting
            listening = Task { [weak self] in for await s in sounds { await self?.hear(s) } }
            emit(.ready)
            emit(.canTalkOver(device.cancelsEcho))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.deafAfter))
                await self?.checkForSound()
            }
        } catch {
            guard isOpen else { return }
            stop()
            emit(.failed((error as? ActionError)?.message ?? "Couldn’t start voice mode: \(error.localizedDescription)"))
        }
    }

    public func stop() {
        isOpen = false
        device.stop()
        feed?.finish()
        orders.finish()
        listening?.cancel()
        (listening, feed, waiting) = (nil, nil, [])
        hush()
        forgetTurn()
    }

    /// Listening to a microphone that gives nothing looks exactly like listening to a quiet room, so it has to be said.
    private func checkForSound() {
        if isOpen, time == 0, waiting.isEmpty { lost("The microphone isn’t giving any sound. Choose another one in System Settings, under Sound, and start voice mode again.") }
    }

    private func lost(_ why: String) {
        guard isOpen else { return }
        stop()
        emit(.failed(why))
    }

    private func mute(_ on: Bool) {
        guard isMuted != on else { return }
        isMuted = on
        guard on else { return }
        if taker.isTalking { drop() } else { sound = [] }
        emit(.level(mic: 0, claude: track.level))
    }

    // MARK: Claude's voice

    private func say(_ text: String) {
        guard isOpen else { return }
        toSay.append(Line(note: note, text: text))
        guard making == nil else { return }
        let id = talk
        making = Task { await self.makeSpeech(id) }
    }

    private func makeSpeech(_ id: Int) async {
        while id == talk, !toSay.isEmpty {
            // Nothing new is said while a person has the floor. If Claude can't be talked over, not while anyone is talking at all.
            if track.secondsLeft > Self.ahead || hasFloor || isHolding || (takesTurns && taker.isTalking && track.secondsLeft == 0) {
                try? await Task.sleep(for: .milliseconds(40)); continue
            }
            let line = toSay.removeFirst()
            noteBeingSaid = line.note
            for await clip in maker.speak(line.text, rate: track.rate) {
                guard id == talk, isOpen else { return }  // cut off meanwhile
                track.add(clip)
                if taker.isTalking { track.duck(true) }
                if !isTalking, !isHolding { (isTalking, talkingSince) = (true, time); emit(.talking(true)); logWait() }
            }
            guard id == talk, isOpen else { return }
        }
        if id == talk { making = nil; wentQuiet() }
    }

    /// Stops talking at once. Returns what had been heard, or nil if Claude was not talking.
    @discardableResult private func hush() -> String? {
        talk += 1
        let waiting = !toSay.isEmpty || making != nil
        toSay = []
        making = nil
        isHolding = false
        let heard = track.cut() ?? (waiting ? track.heard : nil)
        if isTalking { isTalking = false; quietSince = time; emit(.talking(false)) }
        return heard
    }

    /// Everything Claude was asked to say has been said.
    public var isQuiet: Bool { toSay.isEmpty && making == nil && !track.isTalking && !track.isHeld }

    /// Stops mid-sentence for someone who seems to be cutting in. If they are, `hush` follows. If not, `carryOn`.
    private func holdSpeech() -> String? {
        guard !isQuiet, !isHolding else { return nil }
        let heard = track.hold() ?? track.heard
        isHolding = true
        if isTalking {
            isTalking = false; quietSince = time; emit(.talking(false))
            earlyCuts = time - talkingSince < 1.2 ? earlyCuts + 1 : 0
            if earlyCuts >= 3, !oneAtATime { oneAtATime = true; emit(.canTalkOver(false)) }
        }
        return heard
    }

    /// How long the person waited for Claude's first sound. Numbers only, never words.
    private func logWait() {
        guard let due = answerDue else { return }
        answerDue = nil
        let (all, patience) = (time - due.at + due.waited, due.waited)
        log.notice("voice: first sound \(all, format: .fixed(precision: 2)) s after the last word, \(patience, format: .fixed(precision: 2)) s of it making sure they had finished")
    }

    private func carryOn() {
        guard isHolding else { return }
        isHolding = false
        track.resume()
        if track.isTalking, !isTalking { (isTalking, talkingSince) = (true, time); emit(.talking(true)) }
    }

    private func wentQuiet() {
        guard isTalking, isQuiet else { return }
        (isTalking, quietSince) = (false, time)
        emit(.talking(false))
    }

    // MARK: Listening

    private func hear(_ samples: [Float]) {
        guard isOpen else { return }
        waiting += samples
        var from = 0
        while isOpen, waiting.count - from >= Self.slice {
            listen(Array(waiting[from..<from + Self.slice]))
            from += Self.slice
        }
        waiting.removeFirst(min(from, waiting.count))
    }

    private func listen(_ samples: [Float]) {
        time += Double(samples.count) / Self.rate
        // Claude's voice takes a moment to go through the room, so what counts is how loud it was lately.
        claudeLately = max(track.level, claudeLately * 0.8)
        guard !isMuted else { return emit(.level(mic: 0, claude: track.level)) }
        if takesTurns, claudeIsAudible {
            if taker.isTalking { drop() }
            sound = []
            return emit(.level(mic: 0, claude: track.level))
        }
        var sum: Float = 0
        for s in samples { sum += s * s }
        let level = (sum / Float(samples.count)).squareRoot()
        let over = claudeIsAudible ? claudeLately : nil, seconds = Double(samples.count) / Self.rate
        let loud = taker.isLoud(level, over: over ?? 0)
        emit(.level(mic: loud ? level : 0, claude: track.level))
        sound.append((samples, over != nil && !loud, loud))
        if loud, taker.isTalking { voiced += seconds; if track.isTalking || time - quietSince < 0.15 { overlap += seconds } }
        let events = taker.hear(level, for: seconds, over: over)
        if !taker.isTalking, events.isEmpty { keepOnly(Self.lead * 2) }
        for e in events {
            switch e {
            case .began: began()
            case .glance: glance()
            case .ended(let text): ended(text)
            case .nothing:
                // If that was the start of a sentence after all, its first syllable is still there.
                let kept = sound
                drop()
                sound = kept
                keepOnly(Self.lead * 2)
            }
        }
    }

    /// Claude's voice can't be told from a person's, so only one of them talks at a time.
    private var takesTurns: Bool { oneAtATime || !device.cancelsEcho }

    /// Rooms echo, so Claude's voice counts for a little longer than it plays.
    private var claudeIsAudible: Bool { track.isTalking || time - quietSince < 0.4 }

    private func began() {
        turn += 1
        (settled, cutOff, readAgain) = ("", nil, false)
        startedOverClaude = claudeIsAudible
        saidBefore = Remark.words(track.heard).count
        track.duck(true)
        keepOnly(Self.lead + taker.length)
        (overlap, voiced) = (startedOverClaude ? taker.length : 0, taker.length)
    }

    private func keepOnly(_ seconds: Double) {
        var count = sound.reduce(0) { $0 + $1.samples.count }
        while let first = sound.first, count - first.samples.count >= Int(seconds * Self.rate) { count -= first.samples.count; sound.removeFirst() }
    }

    /// The sound to read. What is left of Claude's voice between a person's words is taken out first: it is far too quiet
    /// to count as a voice, but the recogniser hears it well enough to mix its words into theirs.
    private func soundToRead() -> [Float] {
        // A voice starts and ends softly, so a little is kept on both sides of it.
        let before = Int(0.15 * Self.rate), after = Int(0.25 * Self.rate)
        var starts: [Int] = [], count = 0
        for s in sound { starts.append(count); count += s.samples.count }
        let voice = sound.indices.filter { sound[$0].isLoud }.map { (from: starts[$0] - before, to: starts[$0] + sound[$0].samples.count + after) }
        var out: [Float] = [], next = 0
        out.reserveCapacity(count)
        for (i, s) in sound.enumerated() {
            var keep = !s.isEcho
            if !keep {
                while next < voice.count, voice[next].to < starts[i] { next += 1 }
                keep = next < voice.count && voice[next].from <= starts[i] + s.samples.count
            }
            out += keep ? s.samples : [Float](repeating: 0, count: s.samples.count)
        }
        return out
    }

    /// Reads what was said so far, one stretch at a time.
    private func glance() {
        guard !reading else { readAgain = true; return }
        (reading, readAgain) = (true, false)
        let id = turn, upTo = taker.now, inPause = taker.quiet > 0.15, samples = soundToRead(), reader = self.reader
        Task {
            let r = await reader.read(samples)
            self.saw(r.text, sure: r.confidence, upTo: upTo, count: samples.count, inPause: inPause, turn: id)
        }
    }

    private func saw(_ text: String, sure: Double, upTo: Double, count: Int, inPause: Bool, turn id: Int) {
        reading = false
        defer { if readAgain, taker.isTalking, isOpen { glance() } }
        guard id == turn, taker.isTalking, isOpen else { return }
        let all = [settled, text].filter { !$0.isEmpty }.joined(separator: " ")
        unclear = sure < Self.sure
        if Self.traces { print(String(format: "      %6.2f  read “%@” %.2f upTo %.2f over=%d overlap %.2f/%.2f own=%d said=[%@]", taker.now, all, sure, upTo, startedOverClaude ? 1 : 0, overlap, voiced, Echo.ownWords(all, said: saidMeanwhile), saidMeanwhile.suffix(8).joined(separator: " "))) }
        // Only a voice that was there while Claude talked can be Claude's.
        if startedOverClaude, cutOff == nil, overlap > voiced * 0.5, Echo.isEcho(all, said: saidMeanwhile) {
            taker.wasEcho()
            return drop()
        }
        taker.read(all, upTo: upTo)
        if Double(count) / Self.rate > (inPause ? Self.longest : Self.longest * 2), !all.isEmpty {
            settled = all
            var left = count
            while let first = sound.first, left >= first.samples.count { left -= first.samples.count; sound.removeFirst() }
        }
        guard !all.isEmpty else { return }
        let remark = Remark.of(all, busy: busy || startedOverClaude, asked: asked, answering: answering, unclear: unclear)
        guard remark != .nod, remark != .nothing else { return }  // it may still become a sentence
        // It takes two words of their own to silence Claude, or one that asks for the floor. "Stop" always does.
        if remark == .request, cutOff == nil, !isQuiet, Echo.ownWords(all, said: saidMeanwhile) < 2, !Remark.interrupts(all) { return }
        if cutOff == nil, let heard = holdSpeech() { cutOff = heard; emit(.cutIn) }
        hasFloor = true
        emit(.hearing(all))
    }

    /// Claude said something a moment ago, so "mm-hmm" may be the answer to it.
    private var answering: Bool { time - quietSince < 10 }

    /// What Claude said since shortly before this voice began. Only this can be its own echo.
    private var saidMeanwhile: [String] { Array(Remark.words(track.said).dropFirst(max(0, saidBefore - 4))) }

    private func ended(_ text: String) {
        // "Yeah" as Claude finishes asking something is an answer. "Yeah" while it keeps talking is a nod.
        let remark = Remark.of(text, busy: busy || !isQuiet, asked: asked, answering: answering, unclear: unclear)
        guard remark != .nod, remark != .nothing else {
            // Said in a quiet moment, it may have been meant. Over Claude's voice it was most likely a hum.
            let meant = unclear && isQuiet && !startedOverClaude && ![.nod, .nothing].contains(Remark.of(text, busy: busy, asked: asked, answering: answering))
            drop()
            if meant { emit(.missed) }
            return
        }
        // Someone who really talks over Claude gets the floor within a few words. A voice that never did, and added
        // next to nothing of its own, was Claude's.
        if remark == .request, startedOverClaude, cutOff == nil, overlap > voiced * 0.5,
           Echo.ownWords(text, said: Remark.words(track.said)) < 2, !Remark.interrupts(text) { return drop() }
        let mayBeEcho = startedOverClaude && Echo.isEcho(text, said: Remark.words(track.said))
        if cutOff == nil, !isQuiet { cutOff = track.heard; emit(.cutIn) }
        hush()
        let heard = Heard(text: text, remark: remark, cutOff: cutOff, mayBeEcho: mayBeEcho)
        answerDue = remark == .request ? (time, taker.waited) : nil
        forgetTurn()
        emit(.heard(heard))
    }

    private func drop() {
        forgetTurn()
        carryOn()
        emit(.nothing)
    }

    private func forgetTurn() {
        turn += 1
        if taker.isTalking { taker.drop() }
        (sound, settled, cutOff, readAgain, hasFloor, unclear) = ([], "", nil, false, false, false)
        track.duck(false)
    }
}
