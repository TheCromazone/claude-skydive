import AppKit

MainActor.assumeIsolated {
    if QA.run(CommandLine.arguments) { return }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)  // an ordinary app with a Dock icon, and a menu bar item too
    withExtendedLifetime(delegate) { app.run() }
}
