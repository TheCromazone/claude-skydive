import Foundation

/// Something Claude draws over the screen to point at or explain things. Coordinates are picture pixels.
public enum Shape: Sendable, Equatable {
    case circle(center: Point, radius: Double)
    case box(Rect)
    case arrow(from: Point, to: Point)
    case line([Point])
    case highlight(Rect)
    case label(String, at: Point)

    public static func parse(_ v: JSONValue) throws -> Shape {
        func numbers(_ key: String, _ n: Int) throws -> [Double] {
            guard let a = v[key]?.array?.compactMap(\.number), a.count == n, a.allSatisfy(\.isFinite) else {
                throw ActionError.invalid("A \(v["kind"]?.string ?? "shape") needs \"\(key)\" with \(n) numbers.")
            }
            return a
        }
        func rect() throws -> Rect {
            let b = try numbers("box", 4)
            return Rect(min(b[0], b[2]), min(b[1], b[3]), abs(b[2] - b[0]), abs(b[3] - b[1]))
        }
        switch v["kind"]?.string {
        case "circle":
            // Either a box to surround, or a centre and radius.
            if v["box"] != nil {
                let r = try rect()
                return .circle(center: Point(r.x + r.width / 2, r.y + r.height / 2), radius: max(r.width, r.height) / 2 + 6)
            }
            let c = try numbers("at", 2)
            return .circle(center: Point(c[0], c[1]), radius: min(max(v["radius"]?.number ?? 28, 6), 2000))
        case "box": return .box(try rect())
        case "highlight": return .highlight(try rect())
        case "arrow":
            let f = try numbers("from", 2), t = try numbers("to", 2)
            return .arrow(from: Point(f[0], f[1]), to: Point(t[0], t[1]))
        case "line":
            let pts = (v["points"]?.array ?? []).compactMap { p -> Point? in
                guard let a = p.array?.compactMap(\.number), a.count == 2 else { return nil }
                return Point(a[0], a[1])
            }
            guard pts.count >= 2, pts.count <= 500 else { throw ActionError.invalid("A line needs 2 to 500 points.") }
            return .line(pts)
        case "label":
            let p = try numbers("at", 2)
            guard let t = v["text"]?.string, !t.isEmpty else { throw ActionError.invalid("A label needs \"text\".") }
            return .label(String(t.prefix(280)), at: Point(p[0], p[1]))
        default: throw ActionError.invalid("Unknown shape. Use circle, box, highlight, arrow, line or label.")
        }
    }
}

public enum InkColor: String, Sendable, CaseIterable { case coral, sky, mint, sun, violet }

public struct Drawing: Sendable, Equatable {
    public var shapes: [Shape]
    public var clearsFirst: Bool
    public var color: InkColor

    public init(shapes: [Shape], clearsFirst: Bool = false, color: InkColor = .coral) {
        self.shapes = shapes; self.clearsFirst = clearsFirst; self.color = color
    }

    public static func parse(_ input: JSONValue) throws -> Drawing {
        let shapes = try (input["shapes"]?.array ?? []).prefix(60).map(Shape.parse)
        let clear = input["clear"]?.bool ?? false
        guard clear || !shapes.isEmpty else { throw ActionError.invalid("Nothing to draw. Give \"shapes\" or \"clear\": true.") }
        return Drawing(shapes: shapes, clearsFirst: clear,
                       color: input["color"]?.string.flatMap(InkColor.init(rawValue:)) ?? .coral)
    }
}
