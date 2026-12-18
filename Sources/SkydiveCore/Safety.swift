import Foundation

/// What is under the pointer, or has keyboard focus, when an action is about to run.
public struct TargetInfo: Sendable, Equatable {
    public var appName: String
    public var bundleID: String
    public var processID: Int32?
    /// For a drag, the source alone cannot identify what will receive the drop.
    public struct DragDestination: Sendable, Equatable {
        let bundleID: String, processID: Int32?, role: String, label: String, isSecure: Bool
        public init(_ drop: TargetInfo) {
            bundleID = drop.bundleID; processID = drop.processID
            role = drop.role; label = drop.label; isSecure = drop.isSecure
        }
    }
    public var dragDestination: DragDestination?
    /// A panel check can stop keyboard input before we look up the focused app.
    public private(set) var panelRefusal: String?
    public var role: String
    public var label: String
    public var isSecure: Bool
    /// macOS has not let us into this app yet, so what the control is, or whether it holds a password, is unknown.
    public var needsAccess: Bool

    public init(appName: String = "", bundleID: String = "", role: String = "", label: String = "", isSecure: Bool = false,
                needsAccess: Bool = false, processID: Int32? = nil) {
        self.appName = appName; self.bundleID = bundleID; self.role = role; self.label = label; self.isSecure = isSecure
        self.needsAccess = needsAccess; self.processID = processID
    }

    public static func stoppedByPanel(_ reason: String) -> Self {
        var target = Self(appName: "Claude Skydive", bundleID: SafetyPolicy.ownBundleID)
        target.panelRefusal = reason
        return target
    }

    func sameApp(as other: TargetInfo) -> Bool {
        !bundleID.isEmpty && bundleID.lowercased() == other.bundleID.lowercased() && processID == other.processID
    }
}

public enum Review: Sendable, Equatable {
    case allow
    /// Wait for the person. Nothing happens until they answer; there is no timer that says yes.
    case ask(String)
    case block(String)
}

/// Decides, on this Mac and without asking a model, whether an action may run.
/// This is a second line of defence. Claude is also told to ask first, and the API scans screenshots
/// for injected instructions.
public struct SafetyPolicy: Sendable, Equatable {
    public var blockedApps: Set<String>
    /// Turning this off removes the questions, never the blocks.
    public var asksBeforeRiskyActions: Bool
    /// Show mode: looking, drawing and asking only. Every step that would change something is refused, whoever sends it.
    public var showOnly: Bool

    public init(blockedApps: Set<String> = SafetyPolicy.defaultBlockedApps, asksBeforeRiskyActions: Bool = true, showOnly: Bool = false) {
        self.blockedApps = Set(blockedApps.map { $0.lowercased() })
        self.asksBeforeRiskyActions = asksBeforeRiskyActions
        self.showOnly = showOnly
    }

    public static let showOnlyText = "Show mode is on, so Claude Skydive only looks, draws and explains, and this step was not done. "
        + "Show the person where to click or what to press instead. They can turn Show mode off in Settings, Control."

    static let ownBundleID = "dev.claudeskydive.app"
    static let ownWindow = "A Claude Skydive window covers that point but is hidden in the picture. Ask the person to move the panel or window clear."

    /// Password managers, and Claude's own apps, so Claude can never approve its own permission prompts.
    public static let defaultBlockedApps: Set<String> = [
        "com.apple.passwords", "com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.lastpassmacdesktop",
        "com.apple.securityagent", "com.apple.localauthentication.uiagent",
        "com.apple.usernotificationcenter", "com.apple.accessibility.universalaccessauthwarn",  // macOS permission questions
        "com.anthropic.claudefordesktop", ownBundleID,
    ]

    public static let terminals: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
    ]
    static let messaging: Set<String> = [
        "com.apple.mobilesms", "com.apple.mail", "com.microsoft.outlook", "com.tinyspeck.slackmacgap",
        "com.hnc.discord", "net.whatsapp.whatsapp", "ru.keepcoder.telegram", "org.telegram.desktop",
        "com.microsoft.teams2", "com.facebook.archon", "org.whispersystems.signal-desktop", "com.readdle.smartemail-mac",
    ]
    static let browsers: Set<String> = [
        "com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.browser",
        "company.thebrowser.browser", "company.thebrowser.dia", "com.operasoftware.opera", "com.vivaldi.vivaldi",
        "com.openai.atlas",
    ]

    static let riskyWords: [String] = [
        "send", "send now", "send message", "delete", "delete immediately", "erase", "empty trash", "empty bin",
        "buy", "buy now", "purchase", "pay", "pay now", "place order", "order now", "place your order", "checkout",
        "check out", "subscribe", "unsubscribe", "transfer", "donate", "post", "publish", "tweet", "submit",
        "confirm", "confirm order", "sign", "agree", "accept", "accept all", "allow", "authorize", "grant access",
        "install", "uninstall", "reset", "format", "deactivate", "close account", "log out", "sign out",
        "share", "invite", "merge", "merge pull request", "deploy", "remove", "discard", "don't save", "don’t save",
        "revert changes", "replace", "overwrite", "restart", "shut down",
    ]
    static let clickableRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXLink", "AXMenuButton", "AXPopUpButton", "AXDockItem", "AXCell", "AXImage",
        "AXStaticText", "AXGroup", "AXRadioButton",
    ]

    public func isBlocked(bundleID: String) -> Bool { blockedApps.contains(bundleID.lowercased()) }

    /// The risky word in a control's label, if its label is essentially that action.
    /// "Send" and "Send message to Ana" match. "How to send a parcel (article)" does not.
    public static func riskyWord(in label: String) -> String? {
        let words = label.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'’")).inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty, words.count <= 8 else { return nil }
        let joined = words.joined(separator: " ")
        return riskyWords.filter { joined == $0 || joined.hasPrefix($0 + " ") }.max { $0.count < $1.count }
    }

    public func review(_ action: ComputerAction, target: TargetInfo) -> Review {
        if action.isPassive { return .allow }
        if showOnly { return .block(Self.showOnlyText) }
        if let reason = target.panelRefusal { return .block(reason) }
        if isBlocked(bundleID: target.bundleID) {
            let name = target.appName.isEmpty ? "That app" : target.appName
            switch action {
            case .type, .key, .hold:
                if target.bundleID.lowercased() == Self.ownBundleID {
                    return .block("Claude Skydive has keyboard focus. Ask the person to focus the intended app.")
                }
                return .block("\(name) has keyboard focus and is on the blocked list. Check which app is in front.")
            default:
                if target.bundleID.lowercased() == Self.ownBundleID { return .block(Self.ownWindow) }
            }
            return .block("\(name) is on the blocked list, so Claude Skydive will not touch it.")
        }
        // Without access there is no telling “Send” from “Cancel”, or a name field from a password field.
        if target.needsAccess, !action.isOnlyMoving { return .block(Self.noAccess(to: target)) }
        let app = target.bundleID.lowercased()

        switch action {
        case .type(let text):
            if target.isSecure { return .block("That is a password field. The person has to type it themselves.") }
            return reviewTyping(text, app: app, target: target)
        case .key(let chord, _), .hold(let chord, _):
            return reviewKey(chord, app: app, target: target)
        case .click(_, _, _, _), .mouseDown:
            if target.isSecure { return .block("That is a password field. The person has to click it and type it themselves.") }
            if app == "com.apple.systempreferences", ["AXCheckBox", "AXSwitch"].contains(target.role) {
                return ask("Change the setting “\(target.label.isEmpty ? "this switch" : target.label)”?")
            }
            guard Self.clickableRoles.contains(target.role) || target.role.isEmpty else { return .allow }
            if let word = Self.riskyWord(in: target.label) {
                return ask("Click “\(target.label)” in \(target.appName)?", because: word)
            }
            return .allow
        case .drag(_, _, _), .mouseUp:
            return .allow
        default:
            return .allow
        }
    }

    public static let keysHidden = "A password field has focus. macOS hides the keyboard from Claude Skydive until it loses focus, so the person could "
        + "not stop it with Esc, and it will not touch anything. Ask them to finish there or click somewhere else, then go on."

    static func accessDeclined(to target: TargetInfo, by requester: Requester) -> String {
        "The person did not allow Claude Skydive to control \(target.appName.isEmpty ? "this app" : target.appName). Do not retry it or look for another way in; "
            + "ask what they want instead." + (requester == .person ? "" : " " + askAgain)
    }
    static let askAgain = "If they change their mind, they press “Let It Ask Again” in the Claude Skydive panel."
    static func noAccess(to target: TargetInfo) -> String { noAccessText(target.appName) }
    public static func noAccessText(_ app: String) -> String {
        let name = app.isEmpty ? "this app" : app
        return "macOS has not allowed Claude Skydive to control \(name). Ask the person to add \(name) to Claude Skydive’s apps in "
            + "System Settings, Privacy & Security, \(controlPane). Do not look for another way in."
    }
    /// What System Settings calls the permission to use other apps. macOS 27.3 renamed it for apps that are not assistive technology.
    public static var controlPane: String {
        if #available(macOS 27.3, *) { "System & App Protection Override" } else { "Accessibility" }
    }

    private func ask(_ question: String, because _: String = "") -> Review {
        asksBeforeRiskyActions ? .ask(question) : .allow
    }

    private func reviewTyping(_ text: String, app: String, target: TargetInfo) -> Review {
        guard text.contains(where: \.isNewline) else { return .allow }
        if Self.terminals.contains(app) {
            return ask("Run this in \(target.appName)? \(Self.preview(text))")
        }
        if sendsOnReturn(app: app, target: target) {
            return ask("Type and send in \(target.appName)? \(Self.preview(text))")
        }
        return .allow
    }

    private func reviewKey(_ chord: KeyChord, app: String, target: TargetInfo) -> Review {
        if target.isSecure, case .character = chord.key, !chord.modifiers.contains(.command) {
            return .block("That is a password field. The person has to type it themselves.")
        }
        if chord.isReturn {
            if Self.terminals.contains(app) { return ask("Run the command in \(target.appName)?") }
            let plain = chord.modifiers.isEmpty
            if Self.messaging.contains(app) && (chord.modifiers.contains(.command) || (plain && sendsOnReturn(app: app, target: target))) {
                return ask("Send this in \(target.appName)?")
            }
            if Self.browsers.contains(app), chord.modifiers.contains(.command) || (plain && sendsOnReturn(app: app, target: target)) {
                return ask("Press Return in \(target.appName)? This may send or submit.")
            }
            // Return presses a dialog's highlighted button.
            if plain, target.role == "AXButton", Self.riskyWord(in: target.label) != nil {
                return ask("Press “\(target.label)” in \(target.appName)?")
            }
        }
        if app == "com.apple.mail", chord == KeyChord(key: .character("d"), modifiers: [.command, .shift]) {
            return ask("Send this email?")
        }
        if chord.isBackwardDelete, app == "com.apple.finder", chord.modifiers.contains(.command),
           !chord.modifiers.isDisjoint(with: [.shift, .option]) {
            return ask("Permanently delete in Finder?")
        }
        return .allow
    }

    private func sendsOnReturn(app: String, target: TargetInfo) -> Bool {
        (Self.messaging.contains(app) && app != "com.apple.mail" && app != "com.microsoft.outlook")
            || (Self.browsers.contains(app) && target.role == "AXTextArea")
    }

    static func preview(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ⏎ ")
        return "“" + (flat.count > 140 ? flat.prefix(140) + "…" : flat) + "”"
    }

    /// Spoken answers need a clearer yes than typed ones, because a microphone also hears videos and other people.
    public static func spokenAnswer(_ text: String) -> Bool? {
        let t = text.lowercased().components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'’")).inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
        if ["go ahead", "yes go ahead", "do it", "yes do it", "approve", "approved", "send it", "yes send it"].contains(t) { return true }
        return answer(text) == false ? false : nil
    }

    /// Plain typed answers to a pending question.
    public static func answer(_ text: String) -> Bool? {
        let t = text.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let yes: Set<String> = ["yes", "yeah", "yep", "ok", "okay", "go", "go ahead", "do it", "approve", "approved",
                                "send it", "yes please", "sure", "confirm", "yes go ahead", "yes, go ahead", "yes do it"]
        let no: Set<String> = ["no", "nope", "don't", "don’t", "stop", "cancel", "deny", "no thanks", "wait", "hold on",
                               "don't do that", "don’t do that"]
        if yes.contains(t) { return true }
        if no.contains(t) { return false }
        return nil
    }
}
