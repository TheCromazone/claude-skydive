import CoreGraphics
import CoreVideo

/// Which parts of the picture changed, and when. Tells the reaction to an action from something that was
/// already moving, such as a spinner, a video or another app's animated bar.
struct Motion {
    typealias Instant = ContinuousClock.Instant
    static let side = 32  // pixels
    /// A part that rests longer than this has stopped moving.
    static let rest = Duration.milliseconds(250)

    private(set) var columns = 0, rows = 0
    private var began: [Instant?] = [], last: [Instant?] = []

    mutating func reset(width: Int, height: Int) {
        columns = (width + Self.side - 1) / Self.side
        rows = (height + Self.side - 1) / Self.side
        began = .init(repeating: nil, count: columns * rows)
        last = began
    }

    mutating func note(_ tiles: [Int], at now: Instant) {
        for t in tiles where last.indices.contains(t) {
            if last[t].map({ now - $0 > Self.rest }) ?? true { began[t] = now }
            last[t] = now
        }
    }

    /// The last change, leaving out what was already moving when the action started.
    func lastReaction(since acted: Instant?) -> Instant? { reacting(since: acted).compactMap { last[$0] }.max() }

    /// Where it is, in pixels.
    func area(since acted: Instant?, after t: Instant) -> CGRect {
        reacting(since: acted).filter { last[$0].map { $0 > t } ?? false }.reduce(CGRect.null) {
            $0.union(CGRect(x: $1 % columns * Self.side, y: $1 / columns * Self.side, width: Self.side, height: Self.side))
        }
    }

    private func reacting(since acted: Instant?) -> [Int] {
        last.indices.filter { t in
            guard let start = began[t] else { return false }
            return acted.map { start >= $0 } ?? true
        }
    }

    /// The parts that differ between two pictures of the same size, four bytes to a pixel.
    static func difference(_ a: UnsafeRawPointer, _ aRow: Int, _ b: UnsafeRawPointer, _ bRow: Int, width: Int, height: Int) -> [Int] {
        let columns = (width + side - 1) / side
        var found: [Int] = []
        var hit = [Bool](repeating: false, count: columns)
        for y in 0..<height {
            let p = a + y * aRow, q = b + y * bRow
            if memcmp(p, q, width * 4) != 0 {
                for c in 0..<columns where !hit[c] {
                    let x = c * side * 4
                    if memcmp(p + x, q + x, min(side * 4, width * 4 - x)) != 0 { hit[c] = true }
                }
            }
            if (y + 1) % side == 0 || y == height - 1 {
                for c in 0..<columns where hit[c] { found.append(y / side * columns + c); hit[c] = false }
            }
        }
        return found
    }

    static func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> [Int]? {
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        guard w == CVPixelBufferGetWidth(b), h == CVPixelBufferGetHeight(b) else { return nil }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(a), let q = CVPixelBufferGetBaseAddress(b) else { return nil }
        return difference(p, CVPixelBufferGetBytesPerRow(a), q, CVPixelBufferGetBytesPerRow(b), width: w, height: h)
    }
}
