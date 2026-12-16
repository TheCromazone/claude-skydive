import Foundation

public enum ActionError: Error, Equatable, Sendable {
    /// The request itself makes no sense (bad key name, coordinate off the picture).
    case invalid(String)
    /// The Mac could not do it.
    case failed(String)
    case blocked(String)
    case declined(String)
    case interrupted(String)

    public var message: String {
        switch self {
        case .invalid(let m), .failed(let m), .blocked(let m), .declined(let m), .interrupted(let m): return m
        }
    }
}

public enum MouseButton: String, Sendable { case left, right, middle }
public enum ScrollDirection: String, Sendable { case up, down, left, right }

/// One step on the Mac. Names and fields follow Claude's `computer_toolset_20260801`.
public enum ComputerAction: Sendable, Equatable {
    case screenshot
    case zoom(x0: Double, y0: Double, x1: Double, y1: Double)
    case click(button: MouseButton, count: Int, at: Point?, modifiers: Modifiers)
    case drag(from: Point, to: Point, modifiers: Modifiers)
    case move(Point)
    case mouseDown
    case mouseUp
    case cursorPosition
    case scroll(ScrollDirection, amount: Int, at: Point?, modifiers: Modifiers)
    case type(String)
    case key(KeyChord, times: Int)
    case hold(KeyChord, seconds: Double)
    case wait(seconds: Double)

    public static let names: Set<String> = [
        "screenshot", "zoom", "left_click", "right_click", "middle_click", "double_click", "triple_click",
        "left_click_drag", "mouse_move", "left_mouse_down", "left_mouse_up", "cursor_position", "scroll",
        "type", "key", "hold_key", "wait",
    ]

    public static let longestWait = 30.0

    public static func parse(name: String, input: JSONValue) throws -> ComputerAction {
        func point(_ key: String, required: Bool) throws -> Point? {
            guard let value = input[key], value != .null else {
                if required { throw ActionError.invalid("\(name) needs \"\(key)\".") }
                return nil
            }
            guard let a = value.array, a.count == 2, let x = a[0].number, let y = a[1].number, x.isFinite, y.isFinite
            else { throw ActionError.invalid("\"\(key)\" must be [x, y].") }
            return Point(x, y)
        }
        func text() throws -> String {
            guard let t = input["text"]?.string else { throw ActionError.invalid("\(name) needs \"text\".") }
            return t
        }
        func seconds() throws -> Double {
            guard let d = input["duration"]?.number, d.isFinite, d >= 0 else {
                throw ActionError.invalid("\(name) needs a \"duration\" in seconds.")
            }
            return min(d, longestWait)
        }
        func click(_ button: MouseButton, _ count: Int) throws -> ComputerAction {
            .click(button: button, count: count, at: try point("coordinate", required: false),
                   modifiers: try Modifiers.parse(input["text"]?.string))
        }

        switch name {
        case "screenshot": return .screenshot
        case "zoom":
            guard let r = input["region"]?.array?.compactMap(\.number), r.count == 4, r[2] > r[0], r[3] > r[1] else {
                throw ActionError.invalid("zoom needs \"region\" as [x0, y0, x1, y1].")
            }
            return .zoom(x0: r[0], y0: r[1], x1: r[2], y1: r[3])
        case "left_click": return try click(.left, 1)
        case "right_click": return try click(.right, 1)
        case "middle_click": return try click(.middle, 1)
        case "double_click": return try click(.left, 2)
        case "triple_click": return try click(.left, 3)
        case "left_click_drag":
            return .drag(from: try point("start_coordinate", required: true)!, to: try point("coordinate", required: true)!,
                         modifiers: try Modifiers.parse(input["text"]?.string))
        case "mouse_move": return .move(try point("coordinate", required: true)!)
        case "left_mouse_down": return .mouseDown
        case "left_mouse_up": return .mouseUp
        case "cursor_position": return .cursorPosition
        case "scroll":
            guard let d = input["scroll_direction"]?.string.flatMap(ScrollDirection.init(rawValue:)) else {
                throw ActionError.invalid("scroll needs \"scroll_direction\": up, down, left or right.")
            }
            return .scroll(d, amount: min(max(input["scroll_amount"]?.integer ?? 3, 1), 50),
                           at: try point("coordinate", required: false),
                           modifiers: try Modifiers.parse(input["text"]?.string))
        case "type": return .type(try text())
        case "key":
            return .key(try KeyChord.parse(try text()), times: min(max(input["repeat"]?.integer ?? 1, 1), 100))
        case "hold_key": return .hold(try KeyChord.parse(try text()), seconds: try seconds())
        case "wait": return .wait(seconds: try seconds())
        default: throw ActionError.invalid("Unknown action \"\(name)\".")
        }
    }

    /// Every point this action touches, for bounds checks.
    public var points: [Point] {
        switch self {
        case .click(_, _, let p, _), .scroll(_, _, let p, _): return p.map { [$0] } ?? []
        case .drag(let a, let b, _): return [a, b]
        case .move(let p): return [p]
        case .zoom(let x0, let y0, let x1, let y1): return [Point(x0, y0), Point(x1, y1)]
        default: return []
        }
    }

    /// Actions that only look. They never need review and never fight the person for the mouse.
    public var isPassive: Bool {
        switch self {
        case .screenshot, .zoom, .cursorPosition, .wait: return true
        default: return false
        }
    }

    var isOnlyMoving: Bool { if case .move = self { return true }; return false }
    /// Where the mouse button goes down: one point, or none for wherever the pointer is. nil if this presses no button.
    var pressesAt: [Point]? {
        switch self {
        case .click(_, _, let p, _): return p.map { [$0] } ?? []
        case .drag(let a, _, _): return [a]
        case .mouseDown: return []
        default: return nil
        }
    }

    /// Short present-tense text for the status line.
    public var status: String {
        switch self {
        case .screenshot: return "Looking"
        case .zoom: return "Looking closer"
        case .click(.right, _, _, _): return "Opening a menu"
        case .click(_, let n, _, _): return n > 1 ? "Selecting" : "Clicking"
        case .drag: return "Dragging"
        case .move, .cursorPosition: return "Pointing"
        case .mouseDown, .mouseUp: return "Holding"
        case .scroll: return "Scrolling"
        case .type: return "Typing"
        case .key(let k, _), .hold(let k, _): return "Pressing \(k.label)"
        case .wait: return "Waiting"
        }
    }
}
