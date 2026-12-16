import AppKit
import Carbon.HIToolbox
import SkydiveCore

public enum PointerSpeed: String, CaseIterable, Identifiable, Codable, Sendable {
    case deliberate, balanced, fast
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .deliberate: return "Deliberate"
        case .balanced: return "Balanced"
        case .fast: return "Fast"
        }
    }
    /// Longest glide across the screen, in seconds.
    var glide: Double {
        switch self {
        case .deliberate: return 0.55
        case .balanced: return 0.22
        case .fast: return 0.07
        }
    }
}

/// Moves the Mac's real pointer and presses its keys. Every event carries a tag, so the app can tell
/// its own input from the person's.
public actor Pilot {
    public static let tag: Int64 = 0x5359_4456  // "SYDV"

    private let hardware: CGEventSource?, session: CGEventSource?
    /// Where macOS asks about each app in turn, it refuses input sent in at the hardware level. Input sent in at the
    /// session level is checked against the app it would reach.
    private var appByApp = false
    private var source: CGEventSource? { appByApp ? session : hardware }
    private var heldKeys: [CGKeyCode] = []
    private var heldFlags: CGEventFlags = []
    private var buttonDown = false
    public var speed: PointerSpeed = .balanced
    private var onMove: (@Sendable (CGPoint) -> Void)?

    public init() {
        hardware = CGEventSource(stateID: .hidSystemState)
        session = CGEventSource(stateID: .combinedSessionState)
        for s in [hardware, session] {
            s?.userData = Self.tag
            // By default macOS ignores the real mouse for a moment after a synthetic event. Never do that:
            // the person must always be able to take over.
            s?.localEventsSuppressionInterval = 0
        }
    }

    public func set(speed: PointerSpeed) { self.speed = speed }
    public func set(appByApp: Bool) { self.appByApp = appByApp }
    public func set(onMove: @escaping @Sendable (CGPoint) -> Void) { self.onMove = onMove }

    nonisolated public var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func post(_ e: CGEvent?) throws {
        guard let e else { throw ActionError.failed("macOS refused to create the input event.") }
        e.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        e.post(tap: appByApp ? .cgSessionEventTap : .cghidEventTap)
    }

    private func pause(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

    static func flags(_ m: Modifiers) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.function) { f.insert(.maskSecondaryFn) }
        return f
    }

    // MARK: Pointer

    public func move(to end: CGPoint) async throws {
        let start = pointer
        let distance = hypot(end.x - start.x, end.y - start.y)
        let seconds = speed.glide * min(1, 0.35 + distance / 1400)
        let steps = distance < 3 ? 1 : max(2, Int(seconds * 120))
        // A shallow arc reads as a hand moving rather than a jump.
        let bend = min(distance * 0.08, 40)
        let nx = distance > 0 ? -(end.y - start.y) / distance : 0, ny = distance > 0 ? (end.x - start.x) / distance : 0
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = t * t * (3 - 2 * t)
            let b = sin(t * .pi) * bend
            let p = i == steps ? end : CGPoint(x: start.x + (end.x - start.x) * e + nx * b, y: start.y + (end.y - start.y) * e + ny * b)
            let event = CGEvent(mouseEventSource: source, mouseType: buttonDown ? .leftMouseDragged : .mouseMoved,
                                mouseCursorPosition: p, mouseButton: .left)
            event?.flags = heldFlags
            try post(event)
            onMove?(p)
            if i < steps { try await Task.sleep(for: .microseconds(8300)) }
        }
        try await pause(distance < 3 ? 4 : 14)  // let the app notice the hover before a click
    }

    private static func types(_ b: MouseButton) -> (CGEventType, CGEventType, CGMouseButton) {
        switch b {
        case .left: return (.leftMouseDown, .leftMouseUp, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .center)
        }
    }

    public func click(_ button: MouseButton, count: Int, at p: CGPoint?, modifiers: Modifiers) async throws {
        if let p { try await move(to: p) }
        let at = p ?? pointer
        let (down, up, b) = Self.types(button)
        let flags = heldFlags.union(Self.flags(modifiers))
        for n in 1...max(1, count) {
            for (type, wait) in [(down, 28), (up, n < count ? 45 : 10)] {
                let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: b)
                e?.flags = flags  // set explicitly, or a key the person is holding would change the click
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                try post(e)
                try await pause(wait)
            }
        }
    }

    public func button(down: Bool) async throws {
        let e = CGEvent(mouseEventSource: source, mouseType: down ? .leftMouseDown : .leftMouseUp, mouseCursorPosition: pointer, mouseButton: .left)
        e?.flags = heldFlags
        e?.setIntegerValueField(.mouseEventClickState, value: 1)
        try post(e)
        buttonDown = down
        try await pause(20)
    }

    public func drag(from a: CGPoint, to b: CGPoint, modifiers: Modifiers) async throws {
        try await move(to: a)
        let before = heldFlags
        heldFlags.formUnion(Self.flags(modifiers))
        defer { heldFlags = before }
        do {
            try await button(down: true)
            try await pause(60)  // some apps start a drag only after a short press
            let fast = speed
            if speed == .fast { speed = .balanced }
            defer { speed = fast }
            try await move(to: b)
            try await pause(60)
        } catch {
            try? await button(down: false)
            throw error
        }
        try await button(down: false)
    }

    public func scroll(_ d: ScrollDirection, amount: Int, at p: CGPoint?, modifiers: Modifiers) async throws {
        if let p { try await move(to: p) }
        let steps = min(max(amount, 1), 50) * 2
        let unit: Int32 = 25
        for _ in 0..<steps {
            let v: Int32 = d == .up ? unit : d == .down ? -unit : 0
            let h: Int32 = d == .left ? unit : d == .right ? -unit : 0
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0)
            e?.flags = heldFlags.union(Self.flags(modifiers))
            try post(e)
            try await Task.sleep(for: .microseconds(6000))
        }
    }

    // MARK: Keyboard

    private static let modifierKeys: [(Modifiers, Int)] = [
        (.control, kVK_Control), (.option, kVK_Option), (.shift, kVK_Shift), (.command, kVK_Command), (.function, kVK_Function),
    ]

    /// Finds the key that types a character on the person's current keyboard layout.
    static func keyCode(for c: Character) -> (CGKeyCode, shift: Bool)? {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let wanted = String(c)
        return data.withUnsafeBytes { buf -> (CGKeyCode, shift: Bool)? in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for shift in [false, true] {
                for code in CGKeyCode(0)..<CGKeyCode(51) {
                    var dead: UInt32 = 0, n = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let state = UInt32(shift ? (shiftKey >> 8) & 0xFF : 0)
                    guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), state, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &n, &chars) == noErr, n > 0 else { continue }
                    if String(utf16CodeUnits: chars, count: n) == wanted { return (code, shift) }
                }
            }
            return nil
        }
    }

    private func resolve(_ chord: KeyChord) async throws -> (CGKeyCode?, CGEventFlags) {
        var flags = Self.flags(chord.modifiers)
        switch chord.key {
        case .none: return (nil, flags)
        case .code(let c, _):
            if (123...126).contains(c) { flags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
            return (CGKeyCode(c), flags)
        case .character(let c):
            // Text Input Sources must be read on the main thread.
            let found = await MainActor.run { () -> (CGKeyCode, shift: Bool)? in
                let typed = chord.modifiers.isEmpty ? c : Character(c.lowercased())
                return Self.keyCode(for: typed) ?? Self.keyCode(for: c)
            }
            guard let (code, shift) = found else { throw ActionError.invalid("The keyboard has no \"\(c)\" key. Use type instead.") }
            if shift { flags.insert(.maskShift) }
            return (code, flags)
        }
    }

    private func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        e?.flags = flags.union(heldFlags)
        try post(e)
    }

    public func press(_ chord: KeyChord, times: Int) async throws {
        let (code, flags) = try await resolve(chord)
        guard let code else { return try await hold(chord, seconds: 0.05) }
        for _ in 0..<times {
            try key(code, down: true, flags: flags)
            try await pause(10)
            try key(code, down: false, flags: flags)
            try await pause(times > 1 ? 14 : 8)
        }
    }

    public func hold(_ chord: KeyChord, seconds: Double) async throws {
        let (code, flags) = try await resolve(chord)
        var pressed: [CGKeyCode] = []
        for (m, k) in Self.modifierKeys where chord.modifiers.contains(m) { pressed.append(CGKeyCode(k)) }
        if let code { pressed.append(code) }
        heldKeys += pressed
        heldFlags.formUnion(flags)
        for k in pressed { try key(k, down: true, flags: flags) }
        do { try await Task.sleep(for: .seconds(seconds)) } catch { releaseKeys(); throw error }
        releaseKeys()
    }

    private func releaseKeys() {
        heldFlags = []
        for k in heldKeys.reversed() { try? key(k, down: false, flags: []) }
        heldKeys = []
    }

    public func type(_ text: String) async throws {
        var chunk: [UniChar] = []
        func flush() async throws {
            guard !chunk.isEmpty else { return }
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.flags = []
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                try post(e)
            }
            chunk.removeAll(keepingCapacity: true)
            try await Task.sleep(for: .microseconds(5000))
        }
        for c in text {
            if c.isNewline || c == "\t" {
                try await flush()
                try await press(KeyChord(key: .code(c == "\t" ? 48 : 36, name: "")), times: 1)
                continue
            }
            let units = Array(String(c).utf16)
            if chunk.count + units.count > 16 { try await flush() }
            chunk += units
        }
        try await flush()
    }

    public func releaseEverything() async {
        if buttonDown { try? await button(down: false) }
        if !heldKeys.isEmpty { releaseKeys() }
    }
}
