/// Decides when someone has finished a sentence, from loudness. The recogniser runs up to a second behind the
/// sound, so its words alone would cut people off.
public struct Endpointer: Sendable {
    public var pause = 0.60
    private var floor: Float = 0.004
    private var speech = 0.0, quiet = 0.0, sinceWords = 0.0
    private var hasWords = false
    public init() {}

    public mutating func words() { hasWords = true; sinceWords = 0 }

    /// Feed each slice of sound. Returns true once, when the sentence has ended.
    public mutating func hear(_ level: Float, for seconds: Double) -> Bool {
        // The floor drops at once and rises slowly, so it follows a fan or a street without following speech.
        floor = level < floor ? max(level, 0.0005) : min(floor * Float(1 + 0.25 * seconds), 0.05)
        if level > max(floor * 3, 0.006) { speech += seconds; quiet = 0 } else { quiet += seconds }
        sinceWords += seconds
        let ended = (speech > 0.12 && quiet > pause) || (hasWords && sinceWords > 3)
        if ended { speech = 0; quiet = 0; hasWords = false; sinceWords = 0 }
        else if quiet > 2 { speech = 0 }
        return ended
    }
}
