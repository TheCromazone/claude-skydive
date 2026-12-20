import Foundation

/// One look at the Mac: a picture and the facts that go with it.
public struct Snapshot: Sendable {
    public var jpeg: Data
    public var mapper: DisplayMapper
    public var appName: String
    public var windowTitle: String
    public var displayIndex: Int
    public var displayCount: Int
    /// `Cockpit.watchMark` when it was taken.
    public var watch: Int?

    public init(jpeg: Data, mapper: DisplayMapper, appName: String = "", windowTitle: String = "",
                displayIndex: Int = 1, displayCount: Int = 1, watch: Int? = nil) {
        self.jpeg = jpeg; self.mapper = mapper; self.appName = appName; self.windowTitle = windowTitle
        self.displayIndex = displayIndex; self.displayCount = displayCount; self.watch = watch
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
    /// With `hurry` it waits less: the person has just said something and is waiting for an answer.
    func snapshot(settled: Bool, hurry: Bool) async throws -> Snapshot
    /// Whether the screen has changed and come to rest since `start`, so a wait can end early.
    func hasArrived(since start: ContinuousClock.Instant) async -> Bool
    func zoom(_ region: Rect, on snapshot: Snapshot) async throws -> Data
    func target(of action: ComputerAction, on snapshot: Snapshot) async -> TargetInfo
    /// If the submitted, empty panel still has the keyboard, let it yield before checking focus.
    func preparePanel(clearOf p: Point, on snapshot: Snapshot) async -> Bool
    /// Moves only our floating panel. A successful move still requires a new hit test and review.
    func movePanel(clearOf p: Point, on snapshot: Snapshot) async -> Bool
    /// The front app, only if it also has keyboard focus.
    func focusedFrontTarget() async -> TargetInfo
    /// Moves the pointer to where the next click goes, without pressing.
    func aim(at p: Point, on snapshot: Snapshot) async throws
    /// Returns a short result for Claude, such as "OK".
    func perform(_ action: ComputerAction, on snapshot: Snapshot) async throws -> String
    func type(_ text: String) async throws
    func releaseEverything() async
    func draw(_ drawing: Drawing, on snapshot: Snapshot) async
    func open(_ what: String) async throws -> String
    func outline(on snapshot: Snapshot) async -> String
    func switchDisplay(to index: Int) async throws
    func approve(_ request: ApprovalRequest) async -> Bool
    /// Starts noticing when the person uses the mouse or keyboard, if macOS allows it. Call it before the first `handsOnCount`.
    func startWatching() async
    /// How often the watch for the person has lapsed so far, or nil while it is off. If it has changed since a picture,
    /// nobody knows what the person did in between.
    func watchMark() async -> Int?
    /// Goes up each time the person uses the mouse or keyboard themselves, and whenever noticing that stops.
    func handsOnCount() async -> Int
    /// Returns once the person has left the mouse and keyboard alone for a moment.
    func waitForHandsOff() async
    /// True while macOS hides key presses from us, as it does when a password field has focus. Escape twice would go unnoticed.
    func keysAreHidden() async -> Bool
    /// The app in front, for reading its window.
    func frontTarget() async -> TargetInfo
    /// Has macOS ask the person about one app. `access` then says how that is going, until `doneAsking`.
    func requestAccess(to app: TargetInfo) async
    func access(to app: TargetInfo) async -> AccessAnswer
    func doneAsking() async
}

public enum AccessAnswer: Sendable { case waiting, allowed, declined }

public extension Cockpit {
    func snapshot(settled: Bool, hurry: Bool) async throws -> Snapshot { try await snapshot(settled: settled) }
    func hasArrived(since start: ContinuousClock.Instant) async -> Bool { false }
    func preparePanel(clearOf p: Point, on snapshot: Snapshot) async -> Bool { false }
    func movePanel(clearOf p: Point, on snapshot: Snapshot) async -> Bool { false }
    func focusedFrontTarget() async -> TargetInfo { await frontTarget() }
    func startWatching() async {}
    func keysAreHidden() async -> Bool { false }
    func frontTarget() async -> TargetInfo { TargetInfo() }
    func requestAccess(to app: TargetInfo) async {}
    func access(to app: TargetInfo) async -> AccessAnswer { .allowed }
    func doneAsking() async {}
}
