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
        var lapses = 0
    }
    /// macOS's side of the watch. Tests bring their own.
    final class Tap {
        let isOn: () -> Bool, turnOn: () -> Void, close: () -> Void
        init(isOn: @escaping () -> Bool, turnOn: @escaping () -> Void, close: @escaping () -> Void) { (self.isOn, self.turnOn, self.close) = (isOn, turnOn, close) }
    }
    private let lock = NSLock()
    private var state = State()
    private var tap: Tap?
    private let isAllowed: () -> Bool, open: (Hands) -> Tap?
    /// Called when the person presses Escape twice within a second.
    public var onDoubleEscape: (@Sendable () -> Void)?
    /// Called when the watch ends or has missed something, with how often that has happened.
    var onLapse: (@Sendable (Int) -> Void)?
    /// Mouse events over our own panel are the person using the app, not taking over the Mac.
    public var isOwnPanel: (@Sendable (CGPoint) -> Bool)?

    public static let quiet = Duration.milliseconds(900)

    public convenience init() { self.init(isAllowed: { Permission.accessibility.isGranted || Permission.input.isGranted }, open: Self.listen) }
    init(isAllowed: @escaping () -> Bool, open: @escaping (Hands) -> Tap?) { (self.isAllowed, self.open) = (isAllowed, open) }

    /// Whether macOS still says what the person does. It can stop at any time, such as when the permission is taken away.
    public var isWatching: Bool {
        guard let tap = lock.withLock({ tap }) else { return false }
        if isAllowed(), tap.isOn() { return true }
        drop(tap)
        return false
    }

    /// Needs Accessibility or Input Monitoring permission, and never asks for it. Without it macOS may still agree,
    /// but leaves out the keyboard, and with it Escape.
    @discardableResult public func start() -> Bool {
        if isWatching { return true }
        guard isAllowed(), let new = open(self) else { return false }
        lock.withLock { tap = new }
        return isWatching
    }

    public func stop() { drop(lock.withLock { tap }) }

    /// From here on nobody knows what the person does, so steps that are still running must not count on them being away.
    private func drop(_ old: Tap?) {
        guard let old, let n = lock.withLock({ () -> Int? in
            guard tap === old else { return nil }
            tap = nil
            (state.count, state.lapses) = (state.count + 1, state.lapses + 1)
            return state.lapses
        }) else { return }
        old.close()
        onLapse?(n)
    }

    private static func listen(_ me: Hands) -> Tap? {
        var mask: CGEventMask = 0
        for t: CGEventType in [.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                               .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown, .flagsChanged] {
            mask |= 1 << t.rawValue
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
                                           callback: { _, type, event, me in
            if let me { Unmanaged<Hands>.fromOpaque(me).takeUnretainedValue().handle(type, event) }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(me).toOpaque()) else { return nil }
        let src = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return Tap(isOn: { CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port) }, turnOn: { CGEvent.tapEnable(tap: port, enable: true) }, close: {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        })
    }

    func handle(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // What the person did meanwhile was missed.
            let (tap, n) = lock.withLock { (state.count, state.lapses) = (state.count + 1, state.lapses + 1); return (tap, state.lapses) }
            log.notice("macOS paused the take-over watch")
            tap?.turnOn()
            onLapse?(n)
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

    /// Goes up with each use, and with each lapse: the watch ending or missing something.
    public var count: Int { _ = isWatching; return lock.withLock { state.count } }
    var lapses: Int { _ = isWatching; return lock.withLock { state.lapses } }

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
