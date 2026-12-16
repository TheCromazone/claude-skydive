// A harmless window for testing the real engine. Everything that happens in it is written to a log file.
import AppKit

// "--cover kind x y width height" shows one plain window above others and nothing else, to test who gets a click there.
// It closes when its input does.
if CommandLine.arguments.count == 7, CommandLine.arguments[1] == "--cover" {
    let kind = CommandLine.arguments[2], n = CommandLine.arguments[3...].compactMap(Double.init)
    NSApplication.shared.setActivationPolicy(.accessory)
    let w = NSPanel(contentRect: CGRect(x: n[0], y: NSScreen.screens[0].frame.maxY - n[1] - n[3], width: n[2], height: n[3]),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    w.level = NSWindow.Level(rawValue: kind == "base" ? 3 : 105)
    w.hidesOnDeactivate = false
    w.backgroundColor = kind == "base" ? .systemGray : .systemOrange
    if kind == "through" { w.ignoresMouseEvents = true }
    if kind == "glass" { w.isOpaque = false; w.backgroundColor = .clear; w.ignoresMouseEvents = false }  // invisible, yet takes clicks
    w.orderFrontRegardless()
    print("ready"); fflush(stdout)
    Thread.detachNewThread { while readLine() != nil {}; exit(0) }
    NSApplication.shared.run()
}

let logURL = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory() + "playground.log")
FileManager.default.createFile(atPath: logURL.path, contents: nil)
let log = try! FileHandle(forWritingTo: logURL)
let began = Date()
func note(_ s: String) { log.write(Data(String(format: "%.3f %@\n", Date().timeIntervalSince(began), s).utf8)) }

final class Pad: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ r: NSRect) {
        NSColor.systemTeal.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        ("Pad" as NSString).draw(at: CGPoint(x: 10, y: 8), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
    }
    private func at(_ e: NSEvent) -> String {
        let p = convert(e.locationInWindow, from: nil)
        let m = e.modifierFlags.intersection([.command, .shift, .option, .control])
        return "\(Int(p.x)),\(Int(p.y)) clicks=\(e.clickCount) mods=\(m.rawValue >> 17)"
    }
    override func mouseDown(with e: NSEvent) { note("pad down \(at(e))") }
    override func mouseDragged(with e: NSEvent) { dragged += 1 }
    override func mouseUp(with e: NSEvent) { note("pad up \(at(e)) dragged=\(dragged)"); dragged = 0 }
    override func rightMouseDown(with e: NSEvent) { note("pad right \(at(e))") }
    override func otherMouseDown(with e: NSEvent) { note("pad middle \(at(e))") }
    var dragged = 0
}

/// Reads keys one at a time, the way Calculator and many games do. It sees only the first character of each key press.
final class Keypad: NSView {
    var typed = ""
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); typed = ""; needsDisplay = true; note("keypad focus") }
    override func keyDown(with e: NSEvent) {
        guard let c = e.characters?.first else { return }
        typed.append(c)
        note("keypad key=\(c) code=\(e.keyCode) all=\(typed)")
        needsDisplay = true
    }
    override func draw(_ r: NSRect) {
        NSColor.systemPurple.withAlphaComponent(0.2).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        ("Keypad  " + typed as NSString).draw(at: CGPoint(x: 10, y: 8), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
    }
}

final class Delegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTextViewDelegate, NSWindowDelegate {
    var window: NSWindow!, password: NSView!
    let status = NSTextField(labelWithString: "Nothing yet")
    func applicationDidFinishLaunching(_ n: Notification) {
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Skydive Playground"
        w.delegate = self
        let v = NSView(frame: w.contentLayoutRect)
        w.contentView = v
        func place(_ view: NSView, _ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            view.frame = CGRect(x: x, y: 520 - top - height, width: width, height: height)
            v.addSubview(view)
        }
        for (i, t) in ["Count", "Send", "Delete", "Rename"].enumerated() {
            let b = NSButton(title: t, target: self, action: #selector(press(_:)))
            place(b, 20 + CGFloat(i) * 110, 20, 100, 32)
        }
        let check = NSButton(checkboxWithTitle: "Remember me", target: self, action: #selector(press(_:)))
        place(check, 480, 24, 130, 24)
        let pop = NSPopUpButton()
        pop.addItems(withTitles: ["Small", "Medium", "Large"])
        pop.target = self; pop.action = #selector(choose(_:))
        place(pop, 620, 22, 120, 28)
        let name = NSTextField(); name.placeholderString = "Name"; name.delegate = self; name.identifier = .init("name"); name.setAccessibilityLabel("Name")
        place(name, 20, 70, 340, 26)
        let pass = NSSecureTextField(); pass.placeholderString = "Password"; pass.delegate = self; pass.identifier = .init("password")
        place(pass, 380, 70, 360, 26)
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.delegate = self; text.font = .systemFont(ofSize: 14); text.isAutomaticSpellingCorrectionEnabled = false; text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false; text.isAutomaticTextCompletionEnabled = false
        text.inlinePredictionType = .no
        place(scroll, 20, 110, 340, 170)
        place(Pad(), 380, 110, 360, 170)
        let slider = NSSlider(value: 20, minValue: 0, maxValue: 100, target: self, action: #selector(slide(_:)))
        place(slider, 20, 295, 340, 24)
        place(NSButton(title: "Focus password", target: self, action: #selector(focusPassword)), 20, 335, 160, 32)
        place(Keypad(), 20, 385, 340, 34)
        let list = NSTextView.scrollableTextView()
        let rows = list.documentView as! NSTextView
        rows.isEditable = false; rows.string = (1...200).map { "Row \($0)" }.joined(separator: "\n"); rows.font = .systemFont(ofSize: 14)
        list.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: list.contentView, queue: .main) { _ in
            note("list y=\(Int(list.contentView.bounds.minY))")
        }
        place(list, 380, 295, 360, 170)
        place(status, 20, 480, 700, 22)
        w.center()
        // Low on the screen, clear of the panel at the top.
        if let v = NSScreen.main?.visibleFrame { w.setFrameOrigin(CGPoint(x: w.frame.minX, y: v.minY + 10)) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window = w
        password = pass
        note("ready window=\(w.windowNumber)")
    }
    func say(_ s: String) { note(s); status.stringValue = s }
    @objc func press(_ b: NSButton) { say("button \(b.title) state=\(b.state.rawValue)") }
    /// Stands in for a person at a password field: it has focus for five seconds.
    @objc func focusPassword() {
        say("password focus on")
        window.makeFirstResponder(password)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.window.makeFirstResponder(nil); self.say("password focus off") }
    }
    @objc func choose(_ b: NSPopUpButton) { say("menu \(b.titleOfSelectedItem ?? "")") }
    @objc func slide(_ s: NSSlider) { note("slider \(Int(s.doubleValue))") }
    func controlTextDidChange(_ n: Notification) { let f = n.object as! NSTextField; note("field \(f.identifier!.rawValue)=\(f.stringValue)") }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool { note("command \(NSStringFromSelector(s))"); return false }
    func textDidChange(_ n: Notification) { note("text=" + (n.object as! NSTextView).string.replacingOccurrences(of: "\n", with: "⏎")) }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let menu = NSMenu(), sub = NSMenuItem(), edit = NSMenuItem(), appMenu = NSMenu(), editMenu = NSMenu(title: "Edit")
appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
for (t, s, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
    editMenu.addItem(withTitle: t, action: s, keyEquivalent: k)
}
sub.submenu = appMenu; edit.submenu = editMenu
menu.items = [sub, edit]
app.mainMenu = menu
let delegate = Delegate()
app.delegate = delegate
app.run()
