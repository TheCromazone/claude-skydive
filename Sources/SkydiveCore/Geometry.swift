import Foundation

public struct Point: Sendable, Equatable {
    public var x: Double, y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

public struct Size: Sendable, Equatable {
    public var width: Double, height: Double
    public init(_ width: Double, _ height: Double) { self.width = width; self.height = height }
}

public struct Rect: Sendable, Equatable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(_ x: Double, _ y: Double, _ width: Double, _ height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public func contains(_ p: Point) -> Bool {
        p.x >= x && p.y >= y && p.x < x + width && p.y < y + height
    }
}

/// Converts between the picture Claude sees (pixels, top-left origin) and the desktop
/// (global points, top-left origin, the space CGEvent and Accessibility use).
public struct DisplayMapper: Sendable, Equatable {
    public let image: Size
    public let display: Rect

    public init(image: Size, display: Rect) { self.image = image; self.display = display }

    public func isInside(_ p: Point) -> Bool {
        p.x >= 0 && p.y >= 0 && p.x <= image.width && p.y <= image.height
    }

    public func toScreen(_ p: Point) -> Point {
        // Stay half a point inside the display, so an edge click never lands on a neighbouring screen.
        let x = display.x + p.x * display.width / image.width
        let y = display.y + p.y * display.height / image.height
        return Point(min(max(x, display.x + 0.5), display.x + display.width - 0.5),
                     min(max(y, display.y + 0.5), display.y + display.height - 0.5))
    }

    public func toImage(_ p: Point) -> Point {
        Point((p.x - display.x) * image.width / display.width, (p.y - display.y) * image.height / display.height)
    }

    public func toImage(_ r: Rect) -> Rect {
        let o = toImage(Point(r.x, r.y))
        return Rect(o.x, o.y, r.width * image.width / display.width, r.height * image.height / display.height)
    }
}

public enum ImageLimits {
    public static let patch = 28.0
    /// Limits for the models that accept the current computer toolset.
    public static let maxEdge = 2576.0
    public static let maxTokens = 4784.0

    public static func visualTokens(_ s: Size) -> Int {
        Int((s.width / patch).rounded(.up) * (s.height / patch).rounded(.up))
    }

    /// The size to send a display at. The API rejects oversized computer-use pictures instead of
    /// shrinking them, so the result always fits, whatever the display's shape.
    public static func pictureSize(for display: Size, longEdge: Double) -> Size {
        guard display.width > 0, display.height > 0 else { return Size(1, 1) }
        var scale = min(1, min(longEdge, maxEdge) / max(display.width, display.height))
        func sized(_ k: Double) -> Size {
            Size(max(1, (display.width * k).rounded()), max(1, (display.height * k).rounded()))
        }
        while visualTokens(sized(scale)) > Int(maxTokens) { scale *= 0.98 }
        return sized(scale)
    }
}
