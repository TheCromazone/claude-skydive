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
    private let location: @Sendable () -> CGPoint
    private let send: @Sendable (CGEvent, CGEventTapLocation) throws -> Void
    /// Whether the person could still take over. One step can take seconds, so this is asked before every event.
    private var mayGoOn: @Sendable () -> Bool
    /// How often the watch had lapsed when the last step began. Everything held was pressed since.
    private var lapses = 0

    public init() {
        self.init(pointer: { CGEvent(source: nil)?.location ?? .zero }, mayGoOn: Self.notYet, post: { $0.post(tap: $1) })
    }
    /// Until the engine says how to tell.
    static let notYet: @Sendable () -> Bool = { false }

    /// Supply both ends of the event path together, so a simulated pointer never needs real input.
    init(pointer: @escaping @Sendable () -> CGPoint, mayGoOn: @escaping @Sendable () -> Bool = { true },
         post: @escaping @Sendable (CGEvent, CGEventTapLocation) throws -> Void) {
        self.mayGoOn = mayGoOn
        location = pointer
        send = post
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
    /// Before each step. What is held from before the watch last lapsed is let go first.
    func set(appByApp: Bool, lapses: Int, mayGoOn: @escaping @Sendable () -> Bool) async {
        await release(before: lapses)
        (self.appByApp, self.lapses, self.mayGoOn) = (appByApp, lapses, mayGoOn)
    }
    /// This can come late, when someone who can take over again has already pressed something new. That stays pressed.
    func release(before lapses: Int) async { if lapses > self.lapses { await releaseEverything() } }
    public func set(onMove: @escaping @Sendable (CGPoint) -> Void) { self.onMove = onMove }

    nonisolated public var pointer: CGPoint { location() }

    private func checkWatch() throws {
        guard mayGoOn() else {
            throw ActionError.interrupted("Claude Skydive stopped noticing the person partway, so it let go and stopped. Check the new picture before continuing.")
        }
    }

    /// Letting go of what was pressed here is always allowed. A button or key that stays down is worse.
    private func post(_ e: CGEvent?, lettingGo: Bool = false) throws {
        if !lettingGo { try checkWatch() }
        guard let e else { throw ActionError.failed("macOS refused to create the input event.") }
        e.setIntegerValueField(.eventSourceUserData, value: Self.tag)
        try send(e, appByApp ? .cgSessionEventTap : .cghidEventTap)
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
        // BatchRunner has already aimed and checked the receiver. Another hover can change it again.
        let at = p ?? pointer
        let (down, up, b) = Self.types(button)
        let flags = heldFlags.union(Self.flags(modifiers))
        for n in 1...max(1, count) {
            for (type, wait) in [(down, 28), (up, n < count ? 45 : 10)] {
                let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: b)
                e?.flags = flags  // set explicitly, or a key the person is holding would change the click
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                try post(e, lettingGo: type == up)
                do { try await pause(wait) } catch { if type == up { throw error } }  // let go first, even when cancelled
            }
        }
    }

    public func button(down: Bool) async throws {
        // The person may be holding the real one.
        guard down || buttonDown else { throw ActionError.failed("The mouse button was not held down, so there was nothing to let go.") }
        let e = CGEvent(mouseEventSource: source, mouseType: down ? .leftMouseDown : .leftMouseUp, mouseCursorPosition: pointer, mouseButton: .left)
        e?.flags = heldFlags
        e?.setIntegerValueField(.mouseEventClickState, value: 1)
        try post(e, lettingGo: !down)
        buttonDown = down
        try await pause(20)
    }

    static func checkDragStart(_ a: CGPoint, pointer here: CGPoint) throws {
        guard hypot(here.x - a.x, here.y - a.y) <= 1 else {
            throw ActionError.failed("The pointer moved away from the start of the drag. Nothing was dragged.")
        }
    }

    public func drag(from a: CGPoint, to b: CGPoint, modifiers: Modifiers) async throws {
        // Both ends have just been checked after aiming. Never glide a second time before pressing.
        try Self.checkDragStart(a, pointer: pointer)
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
            if buttonDown { try? await button(down: false) }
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

    /// `dead` keys wait for the next key, such as the accent keys on a US International keyboard.
    struct Key: Equatable { var code: CGKeyCode, shift: Bool, dead = false }

    /// Which key types which character on the person's current keyboard layout. Text Input Sources must be read on the main thread.
    @MainActor static func keys() -> [Character: Key] {
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buf in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return [:] }
            var found: [Character: Key] = [:]
            for shift in [false, true] {
                for code in CGKeyCode(0)..<CGKeyCode(51) {
                    var dead: UInt32 = 0, n = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let state = UInt32(shift ? (shiftKey >> 8) & 0xFF : 0)
                    guard UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), state, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &n, &chars) == noErr, n > 0 else { continue }
                    let typed = String(utf16CodeUnits: chars, count: n)
                    guard typed.count == 1, found[typed.first!] == nil else { continue }
                    var waits: UInt32 = 0
                    UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), state, UInt32(LMGetKbdType()), 0, &waits, 4, &n, &chars)
                    found[typed.first!] = Key(code: code, shift: shift, dead: waits != 0)
                }
            }
            return found
        }
    }

    /// False while an input method, such as one for Japanese, would turn plain key presses into something else.
    @MainActor private static func typesPlainly() -> Bool {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(src, kTISPropertyInputSourceType) else { return false }
        return Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue() == kTISTypeKeyboardLayout
    }

    private func resolve(_ chord: KeyChord) async throws -> (CGKeyCode?, CGEventFlags) {
        var flags = Self.flags(chord.modifiers)
        switch chord.key {
        case .none: return (nil, flags)
        case .code(let c, _):
            if (123...126).contains(c) { flags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
            return (CGKeyCode(c), flags)
        case .character(let c):
            let keys = await Self.keys(), typed = chord.modifiers.isEmpty ? c : Character(c.lowercased())
            let found = keys[typed] ?? keys[c]
            guard let found else { throw ActionError.invalid("The keyboard has no \"\(c)\" key. Use type instead.") }
            if found.shift { flags.insert(.maskShift) }
            return (found.code, flags)
        }
    }

    private func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        e?.flags = flags.union(heldFlags)
        try post(e, lettingGo: !down)
    }

    public func press(_ chord: KeyChord, times: Int) async throws {
        let (code, flags) = try await resolve(chord)
        guard let code else { return try await hold(chord, seconds: 0.05) }
        for _ in 0..<times {
            try key(code, down: true, flags: flags)
            try? await pause(10)  // let go first, even when cancelled
            try key(code, down: false, flags: flags)
            try await pause(times > 1 ? 14 : 8)
        }
    }

    public func hold(_ chord: KeyChord, seconds: Double) async throws {
        let (code, flags) = try await resolve(chord)
        var pressed: [CGKeyCode] = []
        for (m, k) in Self.modifierKeys where chord.modifiers.contains(m) { pressed.append(CGKeyCode(k)) }
        if let code { pressed.append(code) }
        heldFlags.formUnion(flags)
        defer { releaseKeys() }
        for k in pressed {
            try key(k, down: true, flags: flags)
            heldKeys.append(k)
        }
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try checkWatch()
            try await Task.sleep(for: min(.milliseconds(50), end - ContinuousClock.now))
        }
    }

    private func releaseKeys() {
        heldFlags = []
        for k in heldKeys.reversed() { try? key(k, down: false, flags: []) }
        heldKeys = []
    }

    /// One key press.
    struct Stroke: Equatable { var key: Key, text: String }

    /// One key press for each character. A press can carry a whole word, and text fields take it, but apps that read keys
    /// one at a time, such as Calculator, see only its first character.
    static func strokes(for text: String, keys: [Character: Key]) -> [Stroke] {
        text.map { c in
            let key = keys[c].flatMap { $0.dead ? nil : $0 }
            return Stroke(key: key ?? Key(code: 0, shift: false), text: String(c))
        }
    }

    /// The press and the release. The text goes along, so the right character arrives whatever the keyboard layout.
    static func events(for stroke: Stroke, source: CGEventSource?) -> [CGEvent?] {
        let units = Array(stroke.text.utf16)
        return [true, false].map { down in
            let e = CGEvent(keyboardEventSource: source, virtualKey: stroke.key.code, keyDown: down)
            e?.flags = stroke.key.shift ? .maskShift : []
            e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            return e
        }
    }

    public func type(_ text: String) async throws {
        let keys = await MainActor.run { Self.typesPlainly() ? Self.keys() : [:] }
        for (i, stroke) in Self.strokes(for: text, keys: keys).enumerated() {
            if stroke.text == "\t" || stroke.text.first!.isNewline {
                try await press(KeyChord(key: .code(stroke.text == "\t" ? 48 : 36, name: "")), times: 1)
                continue
            }
            for (i, e) in Self.events(for: stroke, source: source).enumerated() { try post(e, lettingGo: i == 1) }
            if i % 2 == 1 { try await Task.sleep(for: .microseconds(3000)) }
        }
        try await pause(3)
    }

    public func releaseEverything() async {
        if buttonDown { try? await button(down: false) }
        if !heldKeys.isEmpty { releaseKeys() }
    }
}
