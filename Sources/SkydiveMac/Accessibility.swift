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

    /// What a click at `p` would land on. `isOwnPanel` says whether one of our own panels is there; our
    /// see-through drawing layer is not, so it is looked through.
    static func target(at p: CGPoint, isOwnPanel: Bool) -> TargetInfo {
        let me = ProcessInfo.processInfo.processIdentifier
        if isOwnPanel { return TargetInfo(appName: "Claude Skydive", bundleID: "dev.claudeskydive.app", role: "AXWindow") }
        guard AppAccess.coversEveryApp else {
            // macOS decides app by app, so find out whose window it is before asking that app anything.
            guard let owner = owner(at: p) else { return TargetInfo(needsAccess: true) }
            let t = identity(of: owner)
            guard !t.needsAccess else { return t }
            return hit(app(owner), p).map(info(for:)) ?? t
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        if let e = hit(system, p), pid(of: e) != me { return info(for: e) }
        // Either our drawing layer is on top or the app does not answer. Ask the window list who is there.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows {
            guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner != me,
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0 || layer == 3 || layer == 8 || layer == 101,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b), frame.contains(p)
            else { continue }
            if let e = hit(app(owner), p) { return info(for: e) }
            let running = NSRunningApplication(processIdentifier: owner)
            return TargetInfo(appName: running?.localizedName ?? "", bundleID: running?.bundleIdentifier ?? "")
        }
        return TargetInfo()
    }

    /// Which app this is and whether macOS lets us into it. Asks the app itself nothing.
    static func identity(of pid: pid_t) -> TargetInfo {
        let a = NSRunningApplication(processIdentifier: pid), id = a?.bundleIdentifier ?? ""
        return TargetInfo(appName: a?.localizedName ?? "", bundleID: id, needsAccess: !AppAccess.covers(id))
    }

    /// Whose window is at `p`, from the window list alone.
    static func owner(at p: CGPoint) -> pid_t? {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // The part of each display that the Dock and menu bar leave free, measured from the top left like everything else here.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let free = NSScreen.screens.map { CGRect(x: $0.visibleFrame.minX, y: top - $0.visibleFrame.maxY, width: $0.visibleFrame.width, height: $0.visibleFrame.height) }
        return owner(at: p, windows: Window.all(), displays: DisplayInfo.all().map(\.bounds), free: free, me: ProcessInfo.processInfo.processIdentifier, front: front)
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier  // the desktop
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

    static func owner(at p: CGPoint, windows: [Window], displays: [CGRect], free: [CGRect], me: pid_t, front: pid_t?) -> pid_t? {
        for w in windows where w.pid != me && w.layer >= 0 && w.frame.contains(p) {
            if w.owner == "Window Server" {
                if w.layer == 24 { return front }  // the menu bar belongs to the app in front
                continue  // pointer and recording lights
            }
            // A see-through layer over the whole display, such as another app's drawings. Full-screen apps sit at layer 0.
            if w.layer > 8, displays.contains(where: { w.frame.contains($0) }) {
                if w.owner == "Dock", !free.contains(where: { $0.contains(p) }) { return w.pid }
                continue
            }
            return w.pid
        }
        return nil
    }

    /// Where typing would go.
    static func focused() -> TargetInfo {
        if !AppAccess.coversEveryApp {
            guard let front = NSWorkspace.shared.frontmostApplication else { return TargetInfo(needsAccess: true) }
            let t = identity(of: front.processIdentifier)
            if t.needsAccess { return t }
        }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        // Panels such as Spotlight take the keyboard without becoming the front app, so ask the system first.
        let owner = (AppAccess.coversEveryApp ? element(system, kAXFocusedApplicationAttribute).map(pid(of:)) : nil) ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let owner else { return TargetInfo() }
        let running = NSRunningApplication(processIdentifier: owner)
        var result = element(app(owner), kAXFocusedUIElementAttribute).map(info(for:)) ?? TargetInfo()
        result.appName = running?.localizedName ?? result.appName
        result.bundleID = running?.bundleIdentifier ?? result.bundleID
        // Some apps do not label their password fields but do switch on secure input for them.
        if !SafetyPolicy.terminals.contains(result.bundleID.lowercased()), IsSecureEventInputEnabled(),
           let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           let holder = session["kCGSSessionSecureInputPID"] as? pid_t, holder == owner { result.isSecure = true }
        return result
    }

    static func frontWindowTitle() -> String {
        guard let front = NSWorkspace.shared.frontmostApplication, AppAccess.covers(front.bundleIdentifier ?? ""),  // looking must not raise a question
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
    static func outline(mapper: DisplayMapper, limit: Int = 260, budget: TimeInterval = 1.2) -> String {
        guard let front = NSWorkspace.shared.frontmostApplication else { return "No app is in front." }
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
