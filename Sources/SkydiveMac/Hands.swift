import AppKit
import SkydiveCore

/// Notices when the person uses the mouse or keyboard themselves, so Claude can step aside.
/// It only watches. It never changes, blocks or records what they type.
public final class Hands: @unchecked Sendable {
    private struct State {
        var count = 0
        var last: ContinuousClock.Instant?
        var drift = 0.0
        var driftStart = ContinuousClock.now
        var buttonsDown = 0
        var lastEscape: ContinuousClock.Instant?
    }
    private let lock = NSLock()
    private var state = State()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// Called when the person presses Escape twice within a second.
    public var onDoubleEscape: (@Sendable () -> Void)?
    /// Mouse events over our own panel are the person using the app, not taking over the Mac.
    public var isOwnPanel: (@Sendable (CGPoint) -> Bool)?

    public static let quiet = Duration.milliseconds(900)

    public init() {}

    public var isWatching: Bool { lock.withLock { tap != nil } }

    /// Needs Accessibility permission. Safe to call again after it has been granted.
    @discardableResult public func start() -> Bool {
        if isWatching { return true }
        var mask: CGEventMask = 0
        for t: CGEventType in [.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                               .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown, .flagsChanged] {
            mask |= 1 << t.rawValue
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
                                           callback: { _, type, event, me in
            if let me { Unmanaged<Hands>.fromOpaque(me).takeUnretainedValue().handle(type, event) }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let src = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        lock.withLock { tap = port; source = src }
        return true
    }

    public func stop() {
        let (port, src) = lock.withLock { defer { tap = nil; source = nil }; return (tap, source) }
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        if let src { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
    }

    func handle(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ tap }) { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        if e.getIntegerValueField(.eventSourceUserData) == Pilot.tag { return }
        let isMouse = type != .keyDown && type != .flagsChanged
        if isMouse, isOwnPanel?(e.location) == true { return }
        note(type, key: e.getIntegerValueField(.keyboardEventKeycode),
             isRepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0,
             moved: hypot(e.getDoubleValueField(.mouseEventDeltaX), e.getDoubleValueField(.mouseEventDeltaY)),
             sender: e.getIntegerValueField(.eventSourceUnixProcessID))
    }

    /// `sender` is the process that made the input, or 0 for a real mouse or keyboard. Both count: stopping is always safe.
    func note(_ type: CGEventType, key: Int64 = 0, isRepeat: Bool = false, moved: Double = 0, sender: Int64 = 0) {
        let now = ContinuousClock.now
        var escaped = false, tookOver = false
        lock.withLock {
            switch type {
            case .mouseMoved:
                // A knock on the desk is not a person taking over.
                if now - state.driftStart > .milliseconds(300) { state.drift = 0; state.driftStart = now }
                state.drift += moved
                guard state.drift > 10 else { return }
            case .leftMouseDown, .rightMouseDown, .otherMouseDown: state.buttonsDown += 1
            case .leftMouseUp, .rightMouseUp, .otherMouseUp: state.buttonsDown = max(0, state.buttonsDown - 1)
            case .keyDown where key == 53 && !isRepeat:
                if let last = state.lastEscape, now - last < .seconds(1) { escaped = true; state.lastEscape = nil }
                else { state.lastEscape = now }
            default: break
            }
            tookOver = state.last.map { now - $0 > Self.quiet } ?? true
            state.count += 1
            state.last = now
        }
        // Which device and who sent it. Never which key, apart from Escape.
        let from = sender == 0 ? "hardware" : "process \(sender)"
        if tookOver { log.notice("someone else's input: \(type == .keyDown || type == .flagsChanged ? "keyboard" : "mouse", privacy: .public), \(from, privacy: .public)") }
        if type == .keyDown, key == 53, !isRepeat { log.notice("escape\(escaped ? " twice, stopping" : "", privacy: .public), \(from, privacy: .public)") }
        if escaped { onDoubleEscape?() }
    }

    public var count: Int { lock.withLock { state.count } }

    /// Forgets recent activity, such as pressing Return to send a request.
    public func forgive() { lock.withLock { state.last = nil; state.buttonsDown = 0 } }

    public var isBusy: Bool {
        lock.withLock { state.buttonsDown > 0 || state.last.map { ContinuousClock.now - $0 < Self.quiet } ?? false }
    }

    public func waitUntilQuiet() async {
        // A lost mouse-up must not hold Claude back for ever.
        let start = ContinuousClock.now
        while isBusy, !Task.isCancelled {
            if lock.withLock({ state.last.map { ContinuousClock.now - $0 > .seconds(20) } ?? true }), ContinuousClock.now - start > .seconds(20) {
                lock.withLock { state.buttonsDown = 0 }
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }
}
