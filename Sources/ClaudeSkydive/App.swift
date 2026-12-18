import AppKit
import SkydiveCore
import SkydiveMac
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var model: AppModel!
    private var panel: PillPanel!
    private var item: NSStatusItem!
    private var settings: NSWindow?
    private var setup: NSWindow?
    /// The app the person was in before ours.
    private var before: NSRunningApplication?

    func applicationWillFinishLaunching(_ n: Notification) {
        func remember(_ a: NSRunningApplication?) { if let a, a != .current { before = a } }
        remember(NSWorkspace.shared.frontmostApplication)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
            let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { remember(a) }
        }
        NSApp.mainMenu = mainMenu()
    }

    /// Hands the Mac back to the app the person was in, so Claude never works on our own windows.
    private func giveWay() {
        guard NSApp.isActive else { return }
        guard let before, !before.isTerminated else { return NSApp.deactivate() }
        NSApp.yieldActivation(to: before)
        before.activate(from: .current)
    }

    private func mainMenu() -> NSMenu {
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let m = NSMenu(title: title), holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            items.forEach(m.addItem)
            holder.submenu = m
            return holder
        }
        func item(_ title: String, _ action: Selector, _ key: String = "", mine: Bool = false) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if mine { i.target = self }
            return i
        }
        let all = NSMenu()
        all.addItem(menu("Claude Skydive", [
            item("About Claude Skydive", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
            item("Settings…", #selector(showSettings), ",", mine: true), item("Set Up…", #selector(showSetup), mine: true), .separator(),
            item("Hide Claude Skydive", #selector(NSApplication.hide(_:)), "h"), .separator(),
            item("Quit Claude Skydive", #selector(NSApplication.terminate(_:)), "q")]))
        all.addItem(menu("File", [item("New Conversation", #selector(fresh), "n", mine: true), item("Open Panel", #selector(openPanel), "o", mine: true),
                                  item("Close Window", #selector(NSWindow.performClose(_:)), "w")]))
        all.addItem(menu("Edit", [item("Undo", Selector(("undo:")), "z"), .separator(), item("Cut", #selector(NSText.cut(_:)), "x"),
                                  item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"),
                                  item("Select All", #selector(NSText.selectAll(_:)), "a")]))
        return all
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        model = AppModel()
        panel = PillPanel(model: model)
        model.showPanel = { [weak self] in self?.panel.present() }
        model.focusPanel = { [weak self] in self?.panel.takeKeyboard() }
        model.hidePanel = { [weak self] in self?.panel.dismiss() }
        model.isPanelVisible = { [weak self] in self?.panel.isVisible ?? false }
        model.openSetup = { [weak self] in self?.showSetup() }
        model.keepClear = { [weak self] in self?.panel.keepClear(of: $0) }
        model.giveWay = { [weak self] in self?.giveWay() }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Logo.menuBarImage()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        if !model.prefs.finishedSetup || !Permission.allCases.allSatisfy(\.isGranted) { showSetup() }
        else if !CommandLine.arguments.contains("--quiet") { openPanel() }  // the person opened it, not a connected app
    }

    func applicationWillTerminate(_ n: Notification) { model.shutDown() }

    /// Clicking the Dock icon or opening the app again brings up the panel.
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { openPanel(); return false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, _ key: String = "") {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.target = self
        }
        add("Open Claude Skydive  \(model.prefs.shortcut.name)", #selector(openPanel))
        if model.isWorking { add("Stop", #selector(stop)) }
        add("New Conversation", #selector(fresh))
        add("Show Mode", #selector(toggleShowMode))
        menu.items.last?.state = model.prefs.showOnly ? .on : .off
        menu.addItem(.separator())
        add("Settings…", #selector(showSettings), ",")
        add("Set Up…", #selector(showSetup))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Claude Skydive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc func openPanel() { model.openAndFocus() }
    @objc private func stop() { model.stop() }
    @objc private func fresh() { model.newConversation(); openPanel() }
    @objc private func toggleShowMode() { model.prefs.showOnly.toggle() }

    private func window(_ title: String, _ view: some View) -> NSWindow {
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = title
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.center()
        return w
    }

    private func front(_ w: NSWindow) {
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func showSettings() {
        if settings == nil { settings = window("Claude Skydive Settings", SettingsView(model: model)) }
        front(settings!)
    }

    @objc func showSetup() {
        if setup == nil {
            setup = window("Set Up", SetupView(model: model) { [weak self] in
                self?.model.prefs.finishedSetup = true
                self?.setup?.close()
                self?.openPanel()
            })
        }
        front(setup!)
    }
}
