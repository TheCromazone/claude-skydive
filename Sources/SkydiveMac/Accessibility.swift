import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SkydiveCore

/// Reads the interface through macOS Accessibility. Used to know what is about to be clicked
/// (for safety checks) and to list a window's controls for Claude.
public enum AX {
    static let timeout: Float = 0.25

    static func app(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, timeout)  // a hung app must not hang us
        return e
    }

    static func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var out: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &out) == .success ? out : nil
    }

    static func string(_ e: AXUIElement, _ name: String) -> String {
        (value(e, name) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = value(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Reads several attributes in one round trip to the other app, which is much faster than one each.
    static func values(_ e: AXUIElement, _ names: [String]) -> [CFTypeRef?] {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &out) == .success,
              let list = out as? [CFTypeRef], list.count == names.count else { return names.map { _ in nil } }
        return list.map { v in
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v is NSNull ? nil : v
        }
    }

    static func label(of e: AXUIElement, role: String) -> String {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            let s = string(e, name)
            if !s.isEmpty { return s }
        }
        if let t = element(e, kAXTitleUIElementAttribute) {
            let s = string(t, kAXValueAttribute)
            if !s.isEmpty { return s }
        }
        if role == kAXStaticTextRole as String { return string(e, kAXValueAttribute) }
        // A web button often keeps its words in a child.
        if [kAXButtonRole as String, "AXLink", kAXMenuItemRole as String].contains(role),
           let kids = value(e, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids.prefix(4) {
                let r = string(k, kAXRoleAttribute)
                let s = r == kAXStaticTextRole as String ? string(k, kAXValueAttribute) : string(k, kAXTitleAttribute)
                if !s.isEmpty { return s }
            }
        }
        return string(e, kAXHelpAttribute)
    }

    static func info(for e: AXUIElement) -> TargetInfo {
        // Web pages live in helper processes, so the app is whoever owns the window.
        let app = NSRunningApplication(processIdentifier: pid(of: element(e, kAXWindowAttribute) ?? e))
        var element = e
        var role = string(e, kAXRoleAttribute)
        // The pointer is often over an icon or a word inside the control that will receive the click.
        if [kAXStaticTextRole as String, kAXImageRole as String, kAXGroupRole as String, kAXUnknownRole as String].contains(role) {
            var up = e
            for _ in 0..<4 {
                guard let parent = AX.element(up, kAXParentAttribute) else { break }
                let r = string(parent, kAXRoleAttribute)
                if [kAXButtonRole as String, "AXLink", kAXMenuItemRole as String, kAXMenuButtonRole as String,
                    kAXPopUpButtonRole as String].contains(r) { element = parent; role = r; break }
                up = parent
            }
        }
        let secure = string(element, kAXSubroleAttribute) == (kAXSecureTextFieldSubrole as String)
        return TargetInfo(appName: app?.localizedName ?? "", bundleID: app?.bundleIdentifier ?? "", role: role,
                          label: String(label(of: element, role: role).prefix(160)), isSecure: secure)
    }

    static func pid(of e: AXUIElement) -> pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(e, &p)
        return p
    }

    private static func hit(_ root: AXUIElement, _ p: CGPoint) -> AXUIElement? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(p.x), Float(p.y), &found) == .success, let found else { return nil }
        AXUIElementSetMessagingTimeout(found, timeout)
        return found
    }

    /// What a click at `p` would land on. `owner` is whose window that is, from `owner(at:)`.
    static func target(at p: CGPoint, isOwnPanel: Bool, owner: pid_t?) -> TargetInfo {
        if isOwnPanel || owner == ProcessInfo.processInfo.processIdentifier {
            return TargetInfo(appName: "Claude Skydive", bundleID: "dev.claudeskydive.app", role: "AXWindow")
        }
        guard let owner else { return TargetInfo(needsAccess: !AppAccess.coversEveryApp) }
        // macOS may decide app by app, so find out whose window it is before asking that app anything.
        let t = identity(of: owner)
        guard !t.needsAccess else { return t }
        guard let e = hit(app(owner), p) else { return t }
        var result = info(for: e)
        result.processID = owner
        return result
    }

    /// Which app this is and whether macOS lets us into it. Asks the app itself nothing.
    static func identity(of pid: pid_t) -> TargetInfo {
        let a = NSRunningApplication(processIdentifier: pid), id = a?.bundleIdentifier ?? ""
        return TargetInfo(appName: a?.localizedName ?? "", bundleID: id, needsAccess: !AppAccess.covers(id), processID: pid)
    }

    /// The window a mouse press at `p` would go to, whichever app it belongs to. AppKit answers by the rules of a real press:
    /// it passes over windows that let clicks through, such as another app's drawings or pointer, and counts every other one.
    @MainActor public static func windowNumber(at p: CGPoint) -> Int {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return NSWindow.windowNumber(at: CGPoint(x: p.x, y: top - p.y - 0.5), belowWindowWithWindowNumber: 0)
    }

    @MainActor static func receiver(at p: CGPoint) -> Window? {
        let n = windowNumber(at: p)
        guard n > 0, let id = CGWindowID(exactly: n) else { return nil }
        return (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first.flatMap(Window.init)
    }

    /// Whose window that is. The menu bar belongs to the app in front.
    @MainActor static func owner(at p: CGPoint) -> pid_t? {
        guard let w = receiver(at: p) else { return nil }
        guard w.owner == "Window Server" else { return w.pid }
        return w.layer == 24 ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
    }

    /// Where other apps have floating bars, so ours can sit clear of them.
    public static func otherFloatingPanels() -> [CGRect] {
        let displays = DisplayInfo.all().map(\.bounds), me = ProcessInfo.processInfo.processIdentifier
        return Window.all().filter { w in
            w.pid != me && w.owner != "Window Server" && (3..<2000).contains(w.layer) && !displays.contains { w.frame.contains($0) }
        }.map(\.frame)
    }

    struct Window {
        var pid: pid_t, owner: String, layer: Int, frame: CGRect
        init(pid: pid_t, owner: String, layer: Int, frame: CGRect) { self.pid = pid; self.owner = owner; self.layer = layer; self.frame = frame }
        init?(_ w: [String: Any]) {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let layer = w[kCGWindowLayer as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b) else { return nil }
            self.init(pid: pid, owner: w[kCGWindowOwnerName as String] as? String ?? "", layer: layer, frame: frame)
        }
        /// Front to back.
        static func all() -> [Window] {
            (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap(Window.init)
        }
    }

    /// Panels can take the keyboard without becoming the front app. Only full access permits a system-wide query.
    static func focusedPID() -> pid_t? {
        guard AppAccess.coversEveryApp else { return NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        return element(system, kAXFocusedApplicationAttribute).map(pid(of:))
    }

    /// Check permission for the same process we actually query, even if focus changes mid-lookup.
    static func focused() -> TargetInfo {
        guard let owner = focusedPID(), owner > 0 else { return TargetInfo(needsAccess: true) }
        let t = identity(of: owner)
        guard !t.needsAccess else { return t }
        var result = element(app(owner), kAXFocusedUIElementAttribute).map(info(for:)) ?? TargetInfo()
        result.processID = owner
        if !t.appName.isEmpty { result.appName = t.appName }
        if !t.bundleID.isEmpty { result.bundleID = t.bundleID }
        // Some apps do not label their password fields but do switch on secure input for them.
        if !SafetyPolicy.terminals.contains(result.bundleID.lowercased()), IsSecureEventInputEnabled(),
           let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           let holder = session["kCGSSessionSecureInputPID"] as? pid_t, holder == owner { result.isSecure = true }
        return result
    }

    static func frontWindowTitle(_ front: NSRunningApplication?) -> String {
        guard let front, AppAccess.covers(front.bundleIdentifier ?? ""),  // looking must not raise a question
              let w = element(app(front.processIdentifier), kAXFocusedWindowAttribute) else { return "" }
        return string(w, kAXTitleAttribute)
    }

    static func rect(_ position: CFTypeRef?, _ size: CFTypeRef?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    static let interesting: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXComboBox", "AXSlider", "AXTab", "AXTabGroup", "AXMenuItem", "AXMenuBarItem", "AXHeading", "AXStaticText", "AXImage",
        "AXDisclosureTriangle", "AXIncrementor", "AXSwitch", "AXCell", "AXRow", "AXSearchField",
    ]

    /// A compact list of what is in the front window, with centres in picture pixels.
    static func outline(_ front: NSRunningApplication, mapper: DisplayMapper, limit: Int = 260, budget: TimeInterval = 1.2) -> String {
        guard AppAccess.covers(front.bundleIdentifier ?? "") else { return SafetyPolicy.noAccessText(front.localizedName ?? "") }
        let a = app(front.processIdentifier)
        // Chromium and Electron apps build their tree only once something asks for it.
        AXUIElementSetAttributeValue(a, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let window = element(a, kAXFocusedWindowAttribute) ?? element(a, kAXMainWindowAttribute) else {
            return "\(front.localizedName ?? "The front app") has no window that can be read."
        }
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                     kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute]
        let deadline = Date().addingTimeInterval(budget)
        let visible = CGRect(x: mapper.display.x, y: mapper.display.y, width: mapper.display.width, height: mapper.display.height)
        var lines: [String] = []
        var queue: [AXUIElement] = [window]
        var next = 0, cut = false
        while next < queue.count {
            if lines.count >= limit || Date() > deadline || next > 6000 { cut = true; break }
            let v = values(queue[next], names)
            next += 1
            let role = v[0] as? String ?? ""
            let frame = rect(v[5], v[6])
            if let frame, frame.width > 0, !frame.intersects(visible) { continue }  // scrolled out of sight
            if interesting.contains(role), let frame, frame.width >= 2, frame.height >= 2 {
                let secure = (v[1] as? String) == (kAXSecureTextFieldSubrole as String)
                var text = [v[2] as? String, v[3] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? ""
                if text.isEmpty, role == "AXButton" || role == "AXLink" { text = label(of: queue[next - 1], role: role) }
                let value: String = secure ? "hidden" : (v[4] as? String) ?? (v[4] as? NSNumber)?.stringValue ?? ""
                if !(text.isEmpty && value.isEmpty && ["AXImage", "AXCell", "AXRow", "AXStaticText"].contains(role)) {
                    let c = mapper.toImage(Point(frame.midX, frame.midY))
                    var line = "\(role.dropFirst(2)) [\(Int(c.x)), \(Int(c.y))]"
                    if !text.isEmpty { line += " \"\(clean(text))\"" }
                    if !value.isEmpty, value != text { line += " = \"\(clean(value))\"" }
                    if (v[7] as? Bool) == false { line += " (off)" }
                    lines.append(line)
                }
            }
            if let kids = v[8] as? [AXUIElement] { queue.append(contentsOf: kids.prefix(400)) }
        }
        if lines.isEmpty { return "\(front.localizedName ?? "This app") does not describe its controls. Use the picture." }
        return "Controls in \(front.localizedName ?? "the front app"):\n" + lines.joined(separator: "\n") + (cut ? "\n(More controls not listed.)" : "")
    }

    private static func clean(_ s: String) -> String {
        let one = s.split(whereSeparator: \.isNewline).joined(separator: " ")
        return one.count > 100 ? String(one.prefix(100)) + "…" : one
    }
}
