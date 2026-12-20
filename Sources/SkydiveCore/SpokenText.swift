import Foundation

/// Cuts a reply into pieces to say while it is still being written, so Claude starts talking before it has finished writing.
public struct SpeechChunker: Sendable {
    private var rest = ""
    private var saidSomething = false
    /// A first piece may end at a comma once it is this long, to get a voice out sooner.
    static let earlyStart = 28
    /// Nobody can say more than this in one breath.
    static let longest = 240

    public init() {}

    /// Returns the pieces that became complete.
    public mutating func add(_ text: String) -> [String] {
        rest += text
        var out: [String] = []
        while let end = nextBreak() {
            let piece = SpokenText.clean(String(rest[..<end]))
            rest = String(rest[end...])
            if !piece.isEmpty { out.append(piece); saidSomething = true }
        }
        return out
    }

    /// The reply is complete: whatever is left is the last piece.
    public mutating func finish() -> String? {
        defer { self = SpeechChunker() }
        let piece = SpokenText.clean(rest)
        return piece.isEmpty ? nil : piece
    }

    private func nextBreak() -> String.Index? {
        var i = rest.startIndex
        var lastSpace: String.Index?, comma: String.Index?, count = 0
        while i < rest.endIndex {
            count += 1
            let c = rest[i], next = rest.index(after: i)
            if c.isNewline { return next }
            if ".!?…".contains(c) {
                // Wait for the next character: "3.5" and "example.com" go on, and so may "Dr."
                guard next < rest.endIndex else { break }
                var after = next
                while after < rest.endIndex, "\"”’')".contains(rest[after]) { after = rest.index(after: after) }
                if after < rest.endIndex, rest[after].isWhitespace, !Self.isAbbreviation(rest[..<i], c) { return after }
            } else if ",;:—–".contains(c), next < rest.endIndex, rest[next].isWhitespace, comma == nil,
                      rest.distance(from: rest.startIndex, to: i) >= Self.earlyStart { comma = next }
            else if c.isWhitespace, count <= Self.longest { lastSpace = next }
            i = next
        }
        if !saidSomething, let comma { return comma }
        if count > Self.longest { return comma ?? lastSpace }
        return nil
    }

    private static func isAbbreviation(_ before: Substring, _ mark: Character) -> Bool {
        guard mark == "." else { return false }
        let word = before.split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
        return ["mr", "mrs", "ms", "dr", "st", "vs", "etc", "e.g", "i.e", "no", "approx", "a.m", "p.m", "u.s"].contains(word) && word != "etc" && word != "no"
            || (word.count == 1 && word != "i" && word.first?.isLetter == true)
    }
}

/// Text as it should be said. Symbols, links and formatting look fine in the panel and sound terrible.
public enum SpokenText {
    public static func clean(_ text: String) -> String {
        var t = text
        func swap(_ pattern: String, _ with: String) { t = t.replacingOccurrences(of: pattern, with: with, options: .regularExpression) }
        swap(#"\[([^\]]+)\]\([^)]+\)"#, "$1")                          // [words](link)
        swap(#"(?i)\bhttps?://(?:www\.)?([^\s/]+)[^\s]*"#, "$1")        // only the site's name
        swap(#"(?m)^\s{0,3}(?:#{1,6}|[-*•]|\d+[.)])\s+"#, "")           // headings and lists
        swap(#"[*_`~|]{1,3}"#, "")
        swap(#"\s*(?:→|->|⇒|>)\s*"#, ", then ")                        // File > Save
        swap(#"\s*&\s*"#, " and ")
        swap("⌘", "Command ")
        swap("⌥", "Option ")
        swap("⌃", "Control ")
        swap("⇧", "Shift ")
        t = String(t.unicodeScalars.filter { !($0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D) }.map(Character.init))
        swap(#"\s+"#, " ")
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains(where: { $0.isLetter || $0.isNumber }) ? t : ""
    }
}

/// Claude's voice, as a queue of sound that can be lowered or cut at any moment, and that knows what has been heard.
///
/// The audio hardware pulls from it. Everything else talks to it from other threads.
public final class SpeechTrack: @unchecked Sendable {
    public struct Clip: Sendable {
        public var text: String
        public var samples: [Float]
        /// Where each word ends: by this sample, this many characters have been said.
        public var marks: [Mark]
        /// The sentence goes on in the next clip, so there is no breath after this one.
        public var goesOn = false
        public init(text: String, samples: [Float], marks: [Mark] = [], goesOn: Bool = false) {
            self.text = text; self.samples = samples; self.marks = marks; self.goesOn = goesOn
        }
    }
    public struct Mark: Sendable, Equatable {
        public var sample: Int, characters: Int
        public init(sample: Int, characters: Int) { self.sample = sample; self.characters = characters }
    }

    public let rate: Double
    private let lock = NSLock()
    private var clips: [Clip] = []
    private var position = 0
    private var gain: Float = 1, target: Float = 1
    private var heardBefore: [String] = []
    private var cutting = false, held = false, lowered = false
    private var loudness: Float = 0
    /// Called from the audio thread's side when the last clip has been heard in full.
    public var onQuiet: (@Sendable () -> Void)?

    static let ducked: Float = 0.18
    /// How long lowering, raising and cutting take. Shorter than this clicks.
    static let fade = 0.045
    /// Echo cancelling needs a moment to learn the room, so a voice that starts from silence comes in more gently.
    static let fadeIn = 0.12
    private var easingIn = false
    /// A breath between sentences.
    static let breath = 0.10

    public init(rate: Double) { self.rate = rate }

    public var isTalking: Bool { lock.withLock { !clips.isEmpty && !cutting && !held } }
    /// Stopped mid-sentence by `hold`, with more to say.
    public var isHeld: Bool { lock.withLock { held && !clips.isEmpty && !cutting } }
    /// How loud it is right now, for the moving picture in the panel.
    public var level: Float { lock.withLock { loudness } }
    public var secondsLeft: Double { lock.withLock { Double(clips.reduce(0) { $0 + $1.samples.count } - position) / rate } }

    public func add(_ clip: Clip) {
        var c = clip
        if !c.goesOn { c.samples += [Float](repeating: 0, count: Int(Self.breath * rate)) }
        guard !c.samples.isEmpty else { return }
        lock.withLock {
            if cutting { (clips, position, cutting, held, gain) = ([], 0, false, false, 0) }
            if clips.isEmpty { (gain, easingIn) = (min(gain, 0.2), true) }
            clips.append(c)
            aim()
        }
    }

    /// Lowers Claude's voice the moment someone else starts talking, before it is clear whether they mean to interrupt.
    public func duck(_ on: Bool) { lock.withLock { lowered = on; aim() } }
    /// Silence wins over lowered, and lowered over full voice.
    private func aim() { target = cutting || held ? 0 : lowered ? Self.ducked : 1 }

    /// Stops talking. Returns what the person had heard of everything said since `startReply`, or nil if it had already finished.
    @discardableResult public func cut() -> String? {
        lock.withLock {
            guard !clips.isEmpty, !cutting else { return nil }
            let heard = heardNow()
            heardBefore = heard.isEmpty ? [] : [heard]  // the rest of the sentence is never said
            cutting = true
            aim()
            return heard
        }
    }

    /// Falls silent but keeps its place, in case what interrupted it turns out to be nothing. Returns what had been heard.
    @discardableResult public func hold() -> String? {
        lock.withLock {
            guard !clips.isEmpty, !cutting, !held else { return nil }
            held = true
            aim()
            return heardNow()
        }
    }

    /// Carries on after `hold`, from a few words back so the sentence still makes sense.
    public func resume() {
        lock.withLock {
            guard held else { return }
            (held, easingIn) = (false, true)
            aim()
            guard let c = clips.first, !cutting else { return }
            let back = position - Int(0.8 * rate)
            position = c.marks.last { $0.sample <= back }?.sample ?? 0
        }
    }

    /// What was heard before this no longer counts as part of what Claude is saying.
    public func startReply() { lock.withLock { heardBefore = [] } }
    public var heard: String { lock.withLock { heardNow() } }
    /// Everything that has left the loudspeaker, including the word being said right now.
    public var said: String { lock.withLock { heardNow(andThisWord: true) } }

    private func heardNow(andThisWord: Bool = false) -> String {
        var parts = heardBefore
        if let c = clips.first, position > 0, !cutting {
            if c.marks.isEmpty {
                let share = min(1, Double(position) / Double(max(1, c.samples.count)) + (andThisWord ? 0.1 : 0))
                parts.append(Self.wholeWords(c.text, Int(share * Double(c.text.count))))
            } else if andThisWord { parts.append(Self.wholeWords(c.text, c.marks.first { $0.sample > position }?.characters ?? c.text.count)) }
            else if let m = c.marks.last(where: { $0.sample <= position }) { parts.append(Self.wholeWords(c.text, m.characters)) }
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func wholeWords(_ text: String, _ count: Int) -> String {
        let head = text.prefix(count)
        guard head.count < text.count, text.dropFirst(count).first?.isWhitespace == false, head.last?.isWhitespace == false else { return String(head) }
        return head.lastIndex(where: \.isWhitespace).map { String(head[..<$0]) } ?? ""
    }

    /// Fills `out` with the next stretch of sound.
    public func render(into out: UnsafeMutableBufferPointer<Float>) {
        var finished = false
        lock.lock()
        let quick = Float(1 / (Self.fade * rate)), gentle = Float(1 / (Self.fadeIn * rate))
        var sum: Float = 0
        for i in 0..<out.count {
            if gain < target { gain = min(target, gain + (easingIn ? gentle : quick)) } else if gain > target { gain = max(target, gain - quick) }
            else { easingIn = false }
            if cutting, gain == 0 { (clips, position, cutting, held, gain) = ([], 0, false, false, 1); aim(); finished = true }
            guard let c = clips.first, !(held && gain == 0) else { out[i] = 0; continue }
            let s = c.samples[position] * gain
            out[i] = s
            sum += s * s
            position += 1
            if position >= c.samples.count {
                heardBefore.append(c.text)
                clips.removeFirst()
                position = 0
                if clips.isEmpty { finished = true }
            }
        }
        loudness = out.isEmpty ? 0 : (sum / Float(out.count)).squareRoot()
        let tell = finished ? onQuiet : nil
        lock.unlock()
        tell?()
    }
}
