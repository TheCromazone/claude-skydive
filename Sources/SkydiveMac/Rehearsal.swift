import Foundation
import SkydiveCore

/// A room made of numbers, for trying a conversation without a microphone or a loudspeaker: what Claude says comes
/// back as echo, a person's recorded voice is mixed in, and everything is written down with its time.
public final class RehearsalRoom: SoundDevice, @unchecked Sendable {
    public struct Moment: Sendable {
        public var time: Double
        /// How loud Claude and the person were, 0 when silent.
        public var claude: Float, person: Float
    }

    private let lock = NSLock()
    private var loop: Task<Void, Never>?
    private var person: [Float] = []
    private var moments: [Moment] = []
    private var tape: [Float] = []
    private var lost: (@Sendable (String) -> Void)?
    /// How much of Claude's voice the microphone picks up, how late, and the hiss of the room.
    public var echo: Float = 0, echoDelay = 0.05, noise: Float = 0.0006
    public var cancelsEcho = true
    /// Set before `start` to try what happens when the microphone can't be opened.
    public var startProblem: String?
    static let slice = 0.02

    public init() {}

    public func start(playing track: SpeechTrack, hear: @escaping @Sendable ([Float]) -> Void, lost: @escaping @Sendable (String) -> Void) async throws {
        if let startProblem { throw ActionError.failed(startProblem) }
        lock.withLock { self.lost = lost }
        let n = Int(VoiceLine.rate * Self.slice), played = Int(track.rate * Self.slice)
        loop = Task.detached(priority: .userInitiated) { [weak self] in
            var voice = [Float](repeating: 0, count: played)
            var late = [Float](repeating: 0, count: Int(VoiceLine.rate * (self?.echoDelay ?? 0)))
            let began = ContinuousClock.now
            var count = 0
            while !Task.isCancelled, let self {
                voice.withUnsafeMutableBufferPointer { track.render(into: $0) }
                // Down to the microphone's rate, by the nearest sample. Good enough for an echo.
                let heardVoice = (0..<n).map { voice[min(played - 1, Int(Double($0) * track.rate / VoiceLine.rate))] }
                late += heardVoice
                let echoed = Array(late.prefix(n))
                late.removeFirst(n)
                let (said, echo, noise) = self.lock.withLock { () -> ([Float], Float, Float) in
                    let s = Array(self.person.prefix(n))
                    self.person.removeFirst(s.count)
                    return (s + [Float](repeating: 0, count: n - s.count), self.echo, self.noise)
                }
                let mic = (0..<n).map { said[$0] + echoed[$0] * echo + Float.random(in: -1...1) * noise }
                func level(_ x: [Float]) -> Float { (x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))).squareRoot() }
                count += 1
                self.lock.withLock {
                    self.moments.append(Moment(time: Double(count) * Self.slice, claude: level(heardVoice), person: level(said)))
                    self.tape += (0..<n).map { said[$0] + heardVoice[$0] }
                }
                hear(mic)
                try? await Task.sleep(until: began + .seconds(Double(count) * Self.slice), clock: .continuous)
            }
        }
    }

    public func stop() { loop?.cancel(); loop = nil }

    /// As if the microphone had been pulled out.
    public func unplug(_ why: String) { stop(); lock.withLock { lost }?(why) }

    /// The person starts talking now. `samples` is at `VoiceLine.rate`. Returns the time their last word ends.
    @discardableResult public func speak(_ samples: [Float]) -> Double {
        lock.withLock {
            person += samples
            return (moments.last?.time ?? 0) + Double(person.count) / VoiceLine.rate
        }
    }

    public var now: Double { lock.withLock { moments.last?.time ?? 0 } }
    public var history: [Moment] { lock.withLock { moments } }
    /// Everything said in the room by both, at `VoiceLine.rate`, to listen to afterwards.
    public var recording: [Float] { lock.withLock { tape } }

    /// The first time from `start` on when Claude could be heard, or stopped being heard for `quiet` seconds.
    public func whenClaude(talks: Bool, from start: Double, quiet: Double = 0.25) -> Double? {
        let h = history.filter { $0.time >= start }
        if talks { return h.first { $0.claude > 0.003 }?.time }
        var since: Double?
        for m in h {
            if m.claude > 0.003 { since = nil } else if since == nil { since = m.time }
            if let since, m.time - since >= quiet { return since }
        }
        return nil
    }

    /// Waits until Claude is heard, or is no longer heard. Returns nil after `limit` seconds.
    public func waitUntilClaude(talks: Bool, from start: Double? = nil, limit: Double = 10) async -> Double? {
        let from = start ?? now, deadline = ContinuousClock.now + .seconds(limit)
        while ContinuousClock.now < deadline {
            if let t = whenClaude(talks: talks, from: from) { return t }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    public func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
}
