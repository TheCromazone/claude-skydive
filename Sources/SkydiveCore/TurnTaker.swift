import Foundation

/// Decides when someone starts and stops talking. Loudness says when there is a pause; the words say whether the
/// sentence is finished, so "Open Notes and…" gets more time than "Open Notes."
///
/// It knows nothing about microphones or clocks: it is fed slices of sound, and time is how much sound it has heard.
public struct TurnTaker: Sendable {
    public struct Timing: Sendable, Equatable {
        /// Sound needed before it counts as talking. Longer while Claude talks, because some of it comes back through the microphone.
        public var onset = 0.08, onsetOverClaude = 0.16
        /// Quiet before the words are read, and how often they are read while someone is still talking.
        public var glance = 0.20, rereads = 0.45, rereadsOverClaude = 0.28
        /// Quiet that ends a turn: after a finished sentence, after one that could go either way, and after one that clearly goes on.
        public var finished = 0.50, unsure = 1.2, unfinished = 2.0
        /// "Stop" and "hold on" must not wait to see whether more follows.
        public var command = 0.30
        /// A hum or a television can sound like talking forever. Without new words for this long, the turn is over.
        public var noNewWords = 3.0
        /// A voice rises and falls with every syllable. Sound that stays this even for this long is a fan or a hum.
        public var steady = 0.4
        public init() {}
    }
    public enum Event: Sendable, Equatable {
        /// There is a voice. Nothing is known about the words yet.
        case began
        /// Have what was said so far read, and pass it to `read(_:upTo:)`.
        case glance
        /// They are done.
        case ended(String)
        /// It was a cough, a door or a click.
        case nothing
    }

    public var timing: Timing
    private var floor: Float = 0.004
    private var run = 0.0, gap = 0.0
    private var clock = 0.0, lastSound = 0.0, lastGlance = 0.0, lastNews = 0.0, turnStart = 0.0
    private var words = "", readUpTo = -1.0
    private var overClaude = false
    /// How loud Claude's own voice comes back through the microphone, as a share of how loud it is played. Learned from mistakes.
    private var echo: Float = 0
    private var peak: Float = 0, claudePeak: Float = 0
    /// How loud each of the last few moments was, the latest last.
    private var bins: [Float] = [], binEnergy: Float = 0, binTime = 0.0
    static let bin = 0.04
    public private(set) var isTalking = false

    public init(timing: Timing = Timing()) { self.timing = timing }

    /// Seconds of sound heard so far.
    public var now: Double { clock }
    /// How long the current turn has lasted.
    public var length: Double { isTalking ? clock - turnStart : 0 }
    /// How long it has been quiet within the current turn.
    public var quiet: Double { isTalking ? clock - lastSound : 0 }
    /// How long the last turn had been quiet when it was taken as over.
    public private(set) var waited = 0.0
    public func isLoud(_ level: Float, over claude: Float = 0) -> Bool { level > max(floor * 3, 0.006, claude * echo * 1.5) }

    /// Feed each slice of sound, in order. `claude` is how loud Claude is talking, or nil if it isn't.
    public mutating func hear(_ level: Float, for seconds: Double, over claude: Float? = nil) -> [Event] {
        // The floor drops at once and rises slowly, so it follows a fan or a street without following speech.
        floor = level < floor ? max(level, 0.0005) : min(floor * Float(1 + 0.25 * seconds), 0.05)
        clock += seconds
        binEnergy += level * level * Float(seconds)
        binTime += seconds
        if binTime >= Self.bin - 0.001 {
            bins.append((binEnergy / Float(binTime)).squareRoot())
            if bins.count > Int((timing.steady / Self.bin).rounded()) { bins.removeFirst() }
            (binEnergy, binTime) = (0, 0)
        }
        let loud = isLoud(level, over: claude ?? 0)
        if claude != nil, loud { (peak, claudePeak) = (max(peak, level), max(claudePeak, claude ?? 0)) }

        guard isTalking else {
            if loud { run += seconds; gap = 0 } else { gap += seconds; if gap > 0.12 { (run, peak, claudePeak) = (0, 0, 0) } }
            guard run >= (claude != nil ? timing.onsetOverClaude : timing.onset) else { return [] }
            (isTalking, overClaude, words, readUpTo) = (true, claude != nil, "", -1)
            (turnStart, lastSound, lastGlance, lastNews) = (clock - run, clock, clock, clock)
            return [.began]
        }

        // Before the recogniser is asked: it can make "okay" out of a fan.
        if words.isEmpty, isSteady {
            floor = min(max(floor, bins.max() ?? 0), 0.05)  // from now on it is part of the room
            return over(.nothing)
        }
        if loud { lastSound = clock }
        let quiet = clock - lastSound
        // Read once the voice pauses, and now and then before that, so a "stop" does not have to wait for a pause.
        let rereads = overClaude ? timing.rereadsOverClaude : timing.rereads
        if (quiet >= timing.glance && lastGlance <= lastSound) || (quiet < timing.glance && clock - lastGlance >= rereads) {
            lastGlance = clock
            return [.glance]
        }
        if readUpTo >= lastSound {  // the words are complete as far as anyone has spoken
            if words.isEmpty { return quiet >= timing.finished ? over(.nothing) : [] }
            if quiet >= patience(for: words) { return over(.ended(words)) }
        }
        if clock - lastNews >= timing.noNewWords, readUpTo >= 0 { return over(words.isEmpty ? .nothing : .ended(words)) }
        return []
    }

    private var isSteady: Bool {
        guard bins.count >= Int((timing.steady / Self.bin).rounded()), let low = bins.min(), let high = bins.max() else { return false }
        return low > 0.006 && high < low * 1.35
    }

    /// What was said up to `time`, as given by `now` when the glance was asked for.
    public mutating func read(_ text: String, upTo time: Double) {
        guard isTalking, time >= readUpTo else { return }
        readUpTo = time
        if text != words { (words, lastNews) = (text, clock) }
    }

    /// That was Claude's own voice. From now on it takes more than that to count as a person.
    public mutating func wasEcho() {
        if claudePeak > 0 { echo = min(max(echo, peak / claudePeak), 4) }
        drop()
    }

    /// Forgets the current turn.
    public mutating func drop() { (isTalking, run, gap, peak, claudePeak) = (false, 0, 0, 0, 0) }

    private mutating func over(_ e: Event) -> [Event] {
        waited = clock - lastSound
        drop()
        return [e]
    }

    public func patience(for text: String) -> Double {
        switch Remark.of(text, busy: true) {
        case .stop, .wait, .quiet: return timing.command
        case .nod: return timing.finished  // "mm-hmm" is all there is to it
        default: break
        }
        switch Completeness.of(text) {
        case .finished: return timing.finished
        case .unsure: return timing.unsure
        case .unfinished: return timing.unfinished
        }
    }
}

/// Whether a sentence sounds finished, going by how it ends.
public enum Completeness: Sendable, Equatable {
    case finished, unsure, unfinished

    private static let goesOn: Set<String> = [
        "and", "or", "but", "so", "because", "cause", "then", "if", "when", "while", "that", "which", "who", "than", "as",
        "the", "a", "an", "my", "your", "his", "her", "their", "our", "its", "some", "any", "every", "this", "these", "those",
        "to", "of", "in", "on", "at", "for", "from", "with", "by", "into", "onto", "about", "between", "under", "over", "like",
        "is", "are", "was", "were", "be", "can", "could", "would", "should", "will", "i", "we", "they", "he", "she",
        "i'm", "i'd", "i'll", "we'll", "it's", "that's", "there's", "let's", "gonna", "wanna", "please", "also", "maybe", "instead of",
        "um", "uh", "er", "erm", "hmm", "well", "actually", "basically", "called", "named", "says", "saying",
    ]
    /// One word is usually the start of something, unless it is one of these.
    private static let whole: Set<String> = [
        "yes", "yeah", "yep", "yup", "no", "nope", "ok", "okay", "sure", "stop", "wait", "pause", "cancel", "continue", "thanks", "hello", "hi", "hey",
        "goodbye", "bye", "perfect", "great", "cool", "nice", "exactly", "right", "correct", "done", "undo", "again", "both", "neither", "quiet", "what", "why", "go",
    ]

    public static func of(_ text: String) -> Completeness {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(",") || trimmed.hasSuffix("…") || trimmed.hasSuffix("...") || trimmed.hasSuffix("-") || trimmed.hasSuffix("–") { return .unfinished }
        let words = Remark.words(trimmed)
        guard let last = words.last else { return .unsure }
        if words.count == 1 { return whole.contains(last) ? .finished : .unsure }
        // "What is that?" and "Who was she?" end on words that otherwise go on.
        if trimmed.hasSuffix("?"), !["and", "or", "but", "the", "a", "an", "um", "uh", "my", "your"].contains(last) { return .finished }
        if words.count >= 2, words.suffix(2).joined(separator: " ") == "instead of" { return .unfinished }
        // "Click on that", "put it in", "turn it on": finished as often as not.
        if ["that", "this", "these", "those", "in", "on", "over", "it's", "her", "please", "maybe", "instead", "actually", "so", "like", "well"].contains(last), words.count > 2 {
            return .unsure
        }
        if goesOn.contains(last) { return .unfinished }
        // A trailing "and" is often heard as part of the word before it, or as a name: "notesand", "the calendar end", "Dana Rand", "Notes, Anne".
        return last.count > 3 && last.hasSuffix("and") || (words.count > 2 && ["end", "ann", "anne", "rand", "in"].contains(last)) ? .unsure : .finished
    }
}

/// What a spoken sentence is for. The few that must work at once are decided here, without asking Claude.
public enum Remark: Sendable, Equatable {
    /// Something for Claude.
    case request
    /// "Mm-hmm", "okay", "nice": someone showing they listen. Claude carries on.
    case nod
    /// Stop everything.
    case stop
    /// Stop for now and listen.
    case wait
    /// Stop talking, keep working.
    case quiet
    /// End the conversation.
    case goodbye
    /// Only noise such as "um".
    case nothing

    private static let stops: Set<String> = [
        "stop", "stop it", "stop that", "stop this", "stop now", "stop stop", "stop stop stop", "please stop", "stop please", "okay stop", "ok stop", "no stop",
        "stop right there", "stop everything", "cancel", "cancel that", "cancel it", "abort", "never mind", "nevermind", "forget it", "quit it",
    ]
    private static let waits: Set<String> = [
        "wait", "wait wait", "wait wait wait", "hold on", "hang on", "pause", "pause it", "pause that", "one second", "one sec", "one moment", "just a second", "just a sec", "just a moment", "just a minute",
        "wait a second", "wait a sec", "wait a minute", "wait a moment", "hold on a second", "hold on a sec", "hold on a minute", "hang on a second", "hang on a sec", "give me a second", "give me a sec",
        "give me a minute", "give me a moment", "okay wait", "ok wait", "oh wait", "no wait", "wait hold on", "wait no", "hold up", "hold it",
    ]
    private static let quiets: Set<String> = ["be quiet", "quiet", "quiet please", "shh", "shush", "shut up", "stop talking", "please stop talking", "stop speaking", "no talking", "don't talk"]
    private static let goodbyes: Set<String> = [
        "goodbye", "good bye", "bye", "bye bye", "okay bye", "ok bye", "thanks bye", "thank you bye", "goodbye for now", "end voice mode", "stop voice mode", "exit voice mode", "leave voice mode", "close voice mode", "turn off voice mode",
        "turn voice mode off", "stop listening", "end the conversation", "that's all for now", "that'll be all", "hang up",
    ]
    private static let nods: Set<String> = [
        "mm", "mhm", "mm hmm", "mmhmm", "mm hm", "uh huh", "hmm", "hm", "ah", "oh", "aha", "ooh", "yeah", "yeah yeah", "yep", "yup", "yes", "ok", "okay", "okay okay", "ok cool", "okay cool", "okay great", "okay good", "alright", "all right",
        "right", "cool", "nice", "very nice", "great", "good", "perfect", "awesome", "wow", "sweet", "lovely", "sure", "got it", "i see", "sounds good", "looks good", "good job", "nice one", "thanks", "thank you", "exactly", "interesting", "oh nice", "oh cool", "oh wow", "oh okay",
        "yeah okay", "yeah cool", "yeah good", "that's good", "that's great", "that's nice", "that's cool", "that's right", "go on",
    ]
    private static let fillers: Set<String> = ["um", "uh", "er", "erm", "ah", "hmm", "hm", "mm", "eh"]
    private static let yesHums: Set<String> = ["mm hmm", "mhm", "mmhmm", "mm hm", "uh huh"]
    private static let interjections: Set<String> = ["actually", "no", "nope", "hey", "claude", "sorry", "listen", "excuse", "but", "oh", "me", "well", "so"]
    /// "Mm-hmm" and "uh huh": a yes, but not one to act on.
    public static func isYesHum(_ text: String) -> Bool { yesHums.contains(words(text).joined(separator: " ")) }

    /// A single word that people say to get the floor.
    public static func interrupts(_ text: String) -> Bool {
        let w = words(text)
        return !w.isEmpty && w.allSatisfy(interjections.contains) && w.contains { !["but", "oh", "me", "well", "so"].contains($0) }
    }
    /// A hum has no spelling, so it is heard as all sorts of things: "mm han", "mhm", "uh huh".
    private static let hums: Set<String> = ["mm", "mmm", "hm", "hmm", "mhm", "mmhmm", "mh", "han", "hun", "hon", "huh", "uh", "um", "ah", "oh", "eh", "ha", "m", "em", "hmmm"]

    /// "Mm-hmm. Okay, cool." is still only a nod.
    private static func allNods(_ w: [String]) -> Bool {
        guard !w.isEmpty, w.count <= 6 else { return false }
        var ok = [true] + Array(repeating: false, count: w.count)
        for end in 1...w.count {
            for start in max(0, end - 3)..<end where ok[start] && nods.contains(w[start..<end].joined(separator: " ")) { ok[end] = true }
        }
        return ok[w.count]
    }

    /// Lowercase words without punctuation.
    public static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "-", with: " ")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
    }

    /// - Parameters:
    ///   - busy: Claude is working or talking, so "okay" is a nod and not an answer.
    ///   - asked: Claude has just asked something, so "okay" is an answer after all.
    ///   - answering: Claude has just said something, so "mm-hmm" may be the answer to it.
    ///   - unclear: The recogniser was not sure of these words. A hum or a cough reads like that.
    public static func of(_ text: String, busy: Bool, asked: Bool = false, answering: Bool = false, unclear: Bool = false) -> Remark {
        var w = words(text)
        while w.count > 1, let f = w.first, ["hey", "claude", "clyde", "claud"].contains(f), w.contains(where: { $0 != f }) { w.removeFirst() }
        while w.count > 1, ["claude", "clyde", "claud"].contains(w.last!) { w.removeLast() }
        while w.count > 1, let f = w.first, fillers.contains(f), !nods.contains(w.joined(separator: " ")) { w.removeFirst() }
        let t = w.joined(separator: " ")
        if t.isEmpty { return .nothing }
        if stops.contains(t) { return .stop }
        if waits.contains(t) { return .wait }
        if quiets.contains(t) { return .quiet }
        // A few unclear words are never a request: acting on a cough is worse than asking someone to say it again.
        // The words above still count, because stopping for nothing does no harm.
        if unclear, w.count <= 3 { return yesHums.contains(t) && answering && !asked ? .request : busy ? .nod : .nothing }
        if goodbyes.contains(t) { return .goodbye }
        if busy, !asked, allNods(w) { return .nod }
        if yesHums.contains(t) { return asked || answering ? .request : .nothing }  // out of nowhere it is a noise
        if w.allSatisfy(fillers.contains) { return .nothing }
        if w.count <= 3, w.allSatisfy(hums.contains) { return busy ? .nod : .nothing }
        return .request
    }
}

/// Tells Claude's own voice, picked up by the microphone, from a person. Echo cancelling removes most of it; this catches the rest.
public enum Echo {
    /// True when nearly all of what was heard is what Claude was saying at that moment, in the same order.
    public static func isEcho(_ heard: String, said: [String]) -> Bool {
        let h = Remark.words(heard)
        guard !h.isEmpty, !said.isEmpty else { return false }
        // The safe words always count, even if Claude happened to say them.
        switch Remark.of(heard, busy: false) { case .stop, .wait, .quiet: return false; default: break }
        return Double(shared(h, said)) / Double(h.count) >= (h.count <= 2 ? 1 : 0.7)
    }

    /// How many of the words heard are not Claude's own. A voice under Claude's is often heard as a mix of both.
    public static func ownWords(_ heard: String, said: [String]) -> Int {
        let h = Remark.words(heard)
        return h.count - shared(h, said)
    }

    /// The longest run of words, not necessarily next to each other, that both have in the same order.
    private static func shared(_ h: [String], _ said: [String]) -> Int {
        var best = Array(repeating: 0, count: h.count + 1)
        for s in said {
            var diagonal = 0
            for (i, w) in h.enumerated() {
                let above = best[i + 1]
                best[i + 1] = same(w, s) ? diagonal + 1 : max(best[i + 1], best[i])
                diagonal = above
            }
        }
        return best[h.count]
    }

    /// Echo is muffled, so a word's ending is often misheard: "sent" as "send".
    private static func same(_ a: String, _ b: String) -> Bool {
        a == b || (a.count >= 3 && b.count >= 3 && a.prefix(3) == b.prefix(3))
    }
}
