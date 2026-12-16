import Foundation

/// One look at the Mac: a picture and the facts that go with it.
public struct Snapshot: Sendable {
    public var jpeg: Data
    public var mapper: DisplayMapper
    public var appName: String
    public var windowTitle: String
    public var displayIndex: Int
    public var displayCount: Int

    public init(jpeg: Data, mapper: DisplayMapper, appName: String = "", windowTitle: String = "",
                displayIndex: Int = 1, displayCount: Int = 1) {
        self.jpeg = jpeg; self.mapper = mapper; self.appName = appName; self.windowTitle = windowTitle
        self.displayIndex = displayIndex; self.displayCount = displayCount
    }

    public var caption: String {
        var parts = ["Picture \(Int(mapper.image.width))x\(Int(mapper.image.height))"]
        if !appName.isEmpty { parts.append("front app: \(appName)") }
        if !windowTitle.isEmpty { parts.append("window: \(windowTitle.prefix(120))") }
        if displayCount > 1 { parts.append("display \(displayIndex) of \(displayCount)") }
        return parts.joined(separator: ", ") + "."
    }
}

public struct ApprovalRequest: Sendable, Equatable {
    public var question: String
    public init(question: String) { self.question = question }
}

/// Everything the engine needs from the Mac. Tests use a fake one.
public protocol Cockpit: AnyObject, Sendable {
    /// `settled` waits briefly for the screen to stop changing first.
    func snapshot(settled: Bool) async throws -> Snapshot
    func zoom(_ region: Rect, on snapshot: Snapshot) async throws -> Data
    func target(of action: ComputerAction, on snapshot: Snapshot) async -> TargetInfo
    /// Returns a short result for Claude, such as "OK".
    func perform(_ action: ComputerAction, on snapshot: Snapshot) async throws -> String
    func type(_ text: String) async throws
    func releaseEverything() async
    func draw(_ drawing: Drawing, on snapshot: Snapshot) async
    func open(_ what: String) async throws -> String
    func outline(on snapshot: Snapshot) async -> String
    func switchDisplay(to index: Int) async throws
    func approve(_ request: ApprovalRequest) async -> Bool
    /// Goes up each time the person uses the mouse or keyboard themselves.
    func handsOnCount() async -> Int
    /// Returns once the person has left the mouse and keyboard alone for a moment.
    func waitForHandsOff() async
    /// True while macOS hides key presses from us, as it does when a password field has focus. Escape twice would go unnoticed.
    func keysAreHidden() async -> Bool
    /// The app in front, for reading its window.
    func frontTarget() async -> TargetInfo
    func hasAccess(to app: TargetInfo) async -> Bool
    /// Has macOS ask the person about one app.
    func requestAccess(to app: TargetInfo) async
}

public extension Cockpit {
    func keysAreHidden() async -> Bool { false }
    func frontTarget() async -> TargetInfo { TargetInfo() }
    func hasAccess(to app: TargetInfo) async -> Bool { true }
    func requestAccess(to app: TargetInfo) async {}
}
