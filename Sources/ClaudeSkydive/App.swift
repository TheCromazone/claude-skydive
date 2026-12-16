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

    func applicationDidFinishLaunching(_ n: Notification) {
        model = AppModel()
        panel = PillPanel(model: model)
        model.showPanel = { [weak self] in self?.panel.present() }
        model.focusPanel = { [weak self] in self?.panel.takeKeyboard() }
        model.hidePanel = { [weak self] in self?.panel.dismiss() }
        model.isPanelVisible = { [weak self] in self?.panel.isVisible ?? false }
        model.openSetup = { [weak self] in self?.showSetup() }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Logo.menuBarImage()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        if !model.prefs.finishedSetup || !Permission.allCases.allSatisfy(\.isGranted) { showSetup() }
    }

    func applicationWillTerminate(_ n: Notification) { model.shutDown() }

    /// Opening the app again from Finder or the Dock brings up the panel.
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
        menu.addItem(.separator())
        add("Settings…", #selector(showSettings), ",")
        add("Set Up…", #selector(showSetup))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Claude Skydive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc func openPanel() { model.openAndFocus() }
    @objc private func stop() { model.stop() }
    @objc private func fresh() { model.newConversation(); openPanel() }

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
