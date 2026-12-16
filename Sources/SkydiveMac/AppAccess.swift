import AppKit
import ApplicationServices

/// Since macOS 27.3 a person can allow Accessibility for every app, or have macOS ask about each app in turn.
/// `AXIsProcessTrusted` is true in both cases, so the app about to be used has to be checked by name.
public enum AppAccess {
    /// True when no app needs its own permission. Never cached: it can change at any moment.
    public static var coversEveryApp: Bool {
        guard AXIsProcessTrusted() else { return false }
        guard #available(macOS 27.3, *) else { return true }
        return check(kAXTrustedCheckTargetAllApplications as String, prompt: false)
    }

    public static func covers(_ bundleID: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard #available(macOS 27.3, *) else { return true }
        if coversEveryApp { return true }
        return !bundleID.isEmpty && check(bundleID, prompt: false)
    }

    /// Has macOS show its own question about one app. Only the person can answer it.
    ///
    /// macOS asks only about apps the person has put on our list with "Ask First". For any other app it refuses without a
    /// word, which is why `AccessQuestion` watches whether a question really appears. An ordinary accessibility request
    /// raises it; the trust check with a prompt is the second try (`byName`).
    static func ask(about bundleID: String, byName: Bool = false) {
        guard #available(macOS 27.3, *), !bundleID.isEmpty else { return }
        if byName { _ = check(bundleID, prompt: true); return }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard let pid = (running.first(where: \.isActive) ?? running.first)?.processIdentifier else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var window: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window)
        log.notice("asked one app for its window, result \(result.rawValue)")
    }

    @available(macOS 27.3, *) private static func check(_ target: String, prompt: Bool) -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionTargetBundleIdentifier as String: target,
                                       "AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }
}
