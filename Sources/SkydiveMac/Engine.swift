import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import SkydiveCore

public enum Permission: String, CaseIterable, Sendable {
    /// Full Accessibility includes `input`. When macOS asks about each app in turn, it is a switch of its own.
    case accessibility, screen, input

    public var isGranted: Bool {
        switch self {
        case .accessibility: return AXIsProcessTrusted()
        case .screen: return CGPreflightScreenCaptureAccess()
        case .input: return CGPreflightListenEventAccess()
        }
    }

    /// Shows the system's own prompt. Only the person can switch it on.
    public func request() {
        switch self {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screen: _ = CGRequestScreenCaptureAccess()
        case .input: _ = CGRequestListenEventAccess()
        }
    }

    public var settingsURL: URL {
        let pane = switch self { case .accessibility: "Privacy_Accessibility"; case .screen: "Privacy_ScreenCapture"; case .input: "Privacy_ListenEvent" }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

/// Plain facts for troubleshooting. Never what is on screen, typed or said.
let log = Logger(subsystem: "dev.claudeskydive.app", category: "engine")

/// The real Mac, as the engine sees it.
public final class Engine: Cockpit, @unchecked Sendable {
    public struct Options: Sendable, Equatable {
        public var longEdge = 1366.0
        public var speed = PointerSpeed.balanced
        public var blockedApps = SafetyPolicy.defaultBlockedApps
        public init() {}
    }

    public let camera = Camera()
    public let pilot = Pilot()
    public let hands = Hands()
    private let overlay: Overlay
    private let lock = NSLock()
    private var options = Options()
    private var chosen: CGDirectDisplayID?
    private var lastClick: ContinuousClock.Instant?

    /// Asks the person a yes or no question. Set by the app.
    public var onApproval: @Sendable (ApprovalRequest) async -> Bool = { _ in false }
    /// Gives keyboard focus back to the person's app if our own panel has it. Returns whether it had it.
    public var yieldKeyboard: @MainActor @Sendable () -> Bool = { false }
    public var isOwnPanel: @Sendable (CGPoint) -> Bool = { _ in false }

    @MainActor public init(overlay: Overlay) {
        self.overlay = overlay
        Task { [pilot] in
            await pilot.set { p in Task { @MainActor in overlay.pointer(at: p) } }
        }
    }

    public func update(_ new: Options) async {
        lock.withLock { options = new }
        await pilot.set(speed: new.speed)
    }
    private var current: Options { lock.withLock { options } }

    // MARK: Seeing

    private func display(repick: Bool) throws -> (DisplayInfo, Int, Int) {
        let all = DisplayInfo.all()
        guard !all.isEmpty else { throw ActionError.failed("No display is on.") }
        let id = lock.withLock { () -> CGDirectDisplayID? in
            if repick || !all.contains(where: { $0.id == chosen }) { chosen = DisplayInfo.containing(pilot.pointer)?.id }
            return chosen
        }
        let i = all.firstIndex { $0.id == id } ?? 0
        return (all[i], i + 1, all.count)
    }

    /// Starts watching before the person has finished speaking, so the first picture is instant.
    public func warmUp() async {
        guard Permission.screen.isGranted, let (d, _, _) = try? display(repick: true) else { return }
        try? await camera.start(display: d, longEdge: current.longEdge, hiding: current.blockedApps)
    }

    public func coolDown() async { await camera.stop() }

    public func snapshot(settled: Bool) async throws -> Snapshot {
        guard Permission.screen.isGranted else {
            throw ActionError.failed("Turn on Screen Recording for Claude Skydive in System Settings, then reopen the app.")
        }
        let (d, index, count) = try display(repick: !settled)
        try await camera.start(display: d, longEdge: current.longEdge, hiding: current.blockedApps)
        let (jpeg, mapper) = try await camera.picture(settled: settled)
        let front = NSWorkspace.shared.frontmostApplication
        let hidden = current.blockedApps.contains(front?.bundleIdentifier?.lowercased() ?? "")
        return Snapshot(jpeg: jpeg, mapper: mapper, appName: hidden ? "a blocked app" : front?.localizedName ?? "",
                        windowTitle: hidden ? "" : AX.frontWindowTitle(), displayIndex: index, displayCount: count)
    }

    public func zoom(_ region: Rect, on snapshot: Snapshot) async throws -> Data {
        try await camera.zoom(region, mapper: snapshot.mapper)
    }

    public func outline(on snapshot: Snapshot) async -> String {
        if let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, current.blockedApps.contains(id.lowercased()) {
            return "The front app is on the blocked list."
        }
        return AX.outline(mapper: snapshot.mapper)
    }

    public func switchDisplay(to index: Int) async throws {
        let all = DisplayInfo.all()
        guard (1...max(all.count, 1)).contains(index), !all.isEmpty else {
            throw ActionError.invalid("There \(all.count == 1 ? "is 1 display" : "are \(all.count) displays").")
        }
        lock.withLock { chosen = all[index - 1].id }
    }

    // MARK: Acting

    private func point(_ p: Point, _ s: Snapshot) -> CGPoint {
        let q = s.mapper.toScreen(p)
        return CGPoint(x: q.x, y: q.y)
    }

    /// A click needs a moment to move the keyboard focus before we ask where typing would go.
    private func letFocusSettle() async {
        guard let t = lock.withLock({ lastClick }) else { return }
        let left = Duration.milliseconds(90) - (ContinuousClock.now - t)
        if left > .zero { try? await Task.sleep(for: left) }
    }

    /// Keys must go to the person's app, never to our own panel, which they may just have clicked.
    private func aimKeyboard() async {
        if await yieldKeyboard() { try? await Task.sleep(for: .milliseconds(80)) }
    }

    public func target(of action: ComputerAction, on snapshot: Snapshot) async -> TargetInfo {
        switch action {
        case .type, .key, .hold:
            await letFocusSettle()
            await aimKeyboard()
            return AX.focused()
        case .click(_, _, let p, _), .scroll(_, _, let p, _):
            let at = p.map { point($0, snapshot) } ?? pilot.pointer
            return AX.target(at: at, isOwnPanel: isOwnPanel(at))
        case .move(let p):
            let at = point(p, snapshot)
            return AX.target(at: at, isOwnPanel: isOwnPanel(at))
        case .drag(let a, let b, _):
            // Both ends matter: dropping something on a blocked app is as bad as taking something from it.
            let end = point(b, snapshot), start = point(a, snapshot)
            let drop = AX.target(at: end, isOwnPanel: isOwnPanel(end))
            return drop.needsAccess || current.blockedApps.contains(drop.bundleID.lowercased()) ? drop : AX.target(at: start, isOwnPanel: isOwnPanel(start))
        default:
            let at = pilot.pointer
            return AX.target(at: at, isOwnPanel: isOwnPanel(at))
        }
    }

    private func requireControl() async throws {
        guard Permission.accessibility.isGranted else {
            throw ActionError.failed("Turn on Accessibility for Claude Skydive in System Settings so it can use the mouse and keyboard.")
        }
        // Claude only moves while the person can take over or press Escape twice.
        guard hands.start() else {
            log.error("take-over watch refused, listen access \(Permission.input.isGranted)")
            Permission.input.request()
            throw ActionError.failed("Claude Skydive can’t notice the person taking over, so it will not touch anything. Ask them to turn on "
                + "Claude Skydive in System Settings, Privacy & Security, Input Monitoring.")
        }
        guard !IsSecureEventInputEnabled() else { throw ActionError.blocked(SafetyPolicy.keysHidden) }
        await pilot.set(appByApp: !AppAccess.coversEveryApp)
        camera.actionStarts()
    }

    /// macOS turns this on for every app while any password field has focus.
    public func keysAreHidden() async -> Bool { IsSecureEventInputEnabled() }

    /// macOS drops input it does not allow without saying so. Never report a click or a word that did not go through.
    private func delivering(moveOnly: Bool = false, _ act: () async throws -> Void) async throws {
        let appByApp = !AppAccess.coversEveryApp, delivery = Delivery()
        let before = delivery.count(appByApp: appByApp)
        func arrived() -> Bool {
            let now = delivery.count(appByApp: appByApp)
            return moveOnly ? now.moves > before.moves : now.presses > before.presses
        }
        try await act()
        let sent = ContinuousClock.now
        while !arrived() {
            guard ContinuousClock.now - sent < .milliseconds(500) else {
                log.error("macOS dropped our input, every app \(AppAccess.coversEveryApp), post access \(CGPreflightPostEventAccess())")
                throw ActionError.failed("macOS did not let this through, so nothing happened. Ask the person to check Claude Skydive in System Settings, "
                    + "Privacy & Security, Accessibility.")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    public func frontTarget() async -> TargetInfo {
        NSWorkspace.shared.frontmostApplication.map { AX.identity(of: $0.processIdentifier) } ?? TargetInfo()
    }
    public func hasAccess(to app: TargetInfo) async -> Bool { AppAccess.covers(app.bundleID) }
    public func requestAccess(to app: TargetInfo) async {
        log.notice("asking macOS about one app, every app \(AppAccess.coversEveryApp), watch \(self.hands.isWatching), post \(CGPreflightPostEventAccess())")
        AppAccess.ask(about: app.bundleID)
    }

    public func perform(_ action: ComputerAction, on snapshot: Snapshot) async throws -> String {
        switch action {
        case .screenshot, .zoom: return "OK"
        case .wait(let s):
            try await Task.sleep(for: .seconds(s))
            return "OK"
        case .cursorPosition:
            let p = pilot.pointer, q = snapshot.mapper.toImage(Point(p.x, p.y))
            return "X=\(Int(q.x)),Y=\(Int(q.y))"
        default: try await requireControl()
        }
        try await delivering(moveOnly: { if case .move = action { return true }; return false }()) { try await act(action, on: snapshot) }
        return "OK"
    }

    private func act(_ action: ComputerAction, on snapshot: Snapshot) async throws {
        switch action {
        case .click(let b, let n, let at, let m):
            try await pilot.click(b, count: n, at: at.map { point($0, snapshot) }, modifiers: m)
            lock.withLock { lastClick = .now }
        case .drag(let a, let b, let m):
            try await pilot.drag(from: point(a, snapshot), to: point(b, snapshot), modifiers: m)
            lock.withLock { lastClick = .now }
        case .move(let p): try await pilot.move(to: point(p, snapshot))
        case .mouseDown: try await pilot.button(down: true)
        case .mouseUp: try await pilot.button(down: false)
        case .scroll(let d, let n, let at, let m):
            try await pilot.scroll(d, amount: n, at: at.map { point($0, snapshot) }, modifiers: m)
        case .type(let t):
            await aimKeyboard()
            try await pilot.type(t)
        case .key(let k, let times):
            await aimKeyboard()
            try await pilot.press(k, times: times)
        case .hold(let k, let s):
            await aimKeyboard()
            try await pilot.hold(k, seconds: s)
        case .screenshot, .zoom, .wait, .cursorPosition: break
        }
    }

    public func type(_ text: String) async throws {
        try await requireControl()
        guard !text.isEmpty else { return }
        try await delivering { await aimKeyboard(); try await pilot.type(text) }
    }

    public func releaseEverything() async { await pilot.releaseEverything() }

    public func draw(_ drawing: Drawing, on snapshot: Snapshot) async {
        await overlay.draw(drawing, mapper: snapshot.mapper)
    }

    public func approve(_ request: ApprovalRequest) async -> Bool { await onApproval(request) }
    public func handsOnCount() async -> Int { hands.count }
    public func waitForHandsOff() async {
        if Permission.accessibility.isGranted { hands.start() }
        await hands.waitUntilQuiet()
    }

    // MARK: Opening things

    public func open(_ what: String) async throws -> String {
        camera.actionStarts()
        let text = what.trimmingCharacters(in: .whitespacesAndNewlines)
        let blocked = current.blockedApps
        switch Opener.plan(text) {
        case .refuse(let why): throw ActionError.blocked(why)
        case .web(let url):
            guard NSWorkspace.shared.open(url) else { throw ActionError.failed("Couldn’t open \(url.absoluteString).") }
            return "Opening \(url.absoluteString)."
        case .file(let url):
            guard FileManager.default.fileExists(atPath: url.path) else { throw ActionError.failed("There is nothing at \(url.path).") }
            if url.pathExtension == "app" { return try await launch(url, blocked: blocked) }
            if Opener.runsCode(url) {
                throw ActionError.blocked("Opening \(url.lastPathComponent) would run a program. Ask the person to open it themselves.")
            }
            guard NSWorkspace.shared.open(url) else { throw ActionError.failed("Couldn’t open \(url.lastPathComponent).") }
            return "Opening \(url.lastPathComponent)."
        case .app(let name):
            guard let url = Opener.findApp(name) else { throw ActionError.failed("There is no app called “\(name)” on this Mac.") }
            return try await launch(url, blocked: blocked)
        }
    }

    private func launch(_ url: URL, blocked: Set<String>) async throws -> String {
        let id = Bundle(url: url)?.bundleIdentifier ?? ""
        let name = url.deletingPathExtension().lastPathComponent
        if blocked.contains(id.lowercased()) { throw ActionError.blocked("\(name) is on the blocked list, so Claude Skydive will not open it.") }
        let c = NSWorkspace.OpenConfiguration()
        c.activates = true
        do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: c) }
        catch { throw ActionError.failed("Couldn’t open \(name): \(error.localizedDescription)") }
        // Wait for it to come forward, so the next key press lands in the right app.
        for _ in 0..<40 {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == id { return "\(name) is in front." }
            try await Task.sleep(for: .milliseconds(50))
        }
        return "\(name) is opening."
    }
}

public enum Opener {
    public enum Plan: Equatable { case web(URL), file(URL), app(String), refuse(String) }

    public static func plan(_ text: String) -> Plan {
        if text.hasPrefix("/") || text.hasPrefix("~") {
            return .file(URL(fileURLWithPath: (text as NSString).expandingTildeInPath).standardizedFileURL)
        }
        if let u = URL(string: text), let scheme = u.scheme?.lowercased(), text.contains(":") {
            if scheme == "file" { return .file(u.standardizedFileURL) }
            // Other schemes are private doors into apps and can trigger actions without showing anything.
            guard ["http", "https", "mailto", "x-apple.systempreferences"].contains(scheme) else {
                return .refuse("Only web addresses, files and apps can be opened, not \(scheme): links.")
            }
            return .web(u)
        }
        // "example.com/page" without a scheme.
        if !text.contains(" "), let dot = text.firstIndex(of: "."), dot != text.startIndex, !text.hasSuffix(".app"),
           let u = URL(string: "https://" + text), u.host?.contains(".") == true { return .web(u) }
        return .app(text.hasSuffix(".app") ? String(text.dropLast(4)) : text)
    }

    static func runsCode(_ url: URL) -> Bool {
        let risky: Set<String> = ["command", "tool", "sh", "zsh", "bash", "py", "rb", "pl", "terminal", "workflow", "action", "scpt", "applescript",
                                  "scptd", "jar", "pkg", "mpkg", "dmg", "mobileconfig", "shortcut", "prefpane", "kext", "inetloc", "fileloc", "webloc"]
        if risky.contains(url.pathExtension.lowercased()) { return true }
        var isFolder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
        return !isFolder.boolValue && FileManager.default.isExecutableFile(atPath: url.path)
    }

    static func findApp(_ name: String) -> URL? {
        if name.contains("."), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return u }
        let wanted = name.lowercased()
        let fm = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                       fm.homeDirectoryForCurrentUser.path + "/Applications", "/System/Library/CoreServices", "/System/Cryptexes/App/System/Applications"]
        var all: [(String, URL)] = []
        for f in folders {
            for item in (try? fm.contentsOfDirectory(atPath: f)) ?? [] where item.hasSuffix(".app") {
                all.append((String(item.dropLast(4)).lowercased(), URL(fileURLWithPath: f).appendingPathComponent(item)))
            }
        }
        return all.first { $0.0 == wanted }?.1
            ?? all.filter { $0.0.hasSuffix(" " + wanted) || $0.0.hasPrefix(wanted + " ") }.min { $0.0.count < $1.0.count }?.1
    }
}
