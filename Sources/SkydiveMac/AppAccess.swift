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

    /// Shows the system's own question about one app. Only the person can answer it.
    public static func ask(about bundleID: String) {
        guard #available(macOS 27.3, *), !bundleID.isEmpty else { return }
        _ = check(bundleID, prompt: true)
    }

    @available(macOS 27.3, *) private static func check(_ target: String, prompt: Bool) -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionTargetBundleIdentifier as String: target,
                                       "AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }
}
