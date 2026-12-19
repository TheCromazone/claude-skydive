import Carbon.HIToolbox
import Foundation
import Security
import SkydiveCore
import SkydiveMac

/// The Claude API key lives in the login keychain and nowhere else.
enum KeyStore {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.claudeskydive.app",
        kSecAttrAccount as String: "claude-api-key",
    ]
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: String?

    static func load() -> String? {
        if let k = lock.withLock({ cached }) { return k }
        var q = base
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        let k = String(decoding: d, as: UTF8.self)
        lock.withLock { cached = k }
        return k
    }

    static func exists() -> Bool { SecItemCopyMatching(base as CFDictionary, nil) == errSecSuccess }

    @discardableResult static func save(_ key: String) -> Bool {
        remove()
        var q = base
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrLabel as String] = "Claude Skydive API key"
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { return false }
        lock.withLock { cached = key }
        return true
    }

    static func remove() {
        SecItemDelete(base as CFDictionary)
        lock.withLock { cached = nil }
    }
}

enum Shortcut: String, CaseIterable, Identifiable, Codable {
    case controlOptionSpace, optionSpace, controlShiftSpace, commandShiftSpace
    var id: String { rawValue }
    var name: String {
        switch self {
        case .controlOptionSpace: return "⌃⌥ Space"
        case .optionSpace: return "⌥ Space"
        case .controlShiftSpace: return "⌃⇧ Space"
        case .commandShiftSpace: return "⇧⌘ Space"
        }
    }
    var modifiers: Int {
        switch self {
        case .controlOptionSpace: return controlKey | optionKey
        case .optionSpace: return optionKey
        case .controlShiftSpace: return controlKey | shiftKey
        case .commandShiftSpace: return cmdKey | shiftKey
        }
    }
}

enum VoicePace: String, CaseIterable, Identifiable, Codable {
    case slower, normal, faster
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    /// On the synthesiser's scale, where 0.5 is its usual speed.
    var rate: Float { self == .slower ? 0.44 : self == .faster ? 0.55 : 0.5 }
}

/// Everything the person can change, saved as one small record.
struct Prefs: Codable, Equatable {
    var model = ClaudeModel.opus
    var effort = Effort.low
    var fastMode = false
    var speed = PointerSpeed.balanced
    var asksFirst = true
    var extraBlockedApps: [String: String] = [:]  // bundle id: name
    var instructions = ""
    var speaksReplies = false
    var listensOnOpen = false
    /// nil: the best voice installed for their language.
    var voiceID: String?
    var voicePace = VoicePace.normal
    var talksOnOpen = false
    var shortcut = Shortcut.controlOptionSpace
    var allowsMCP = false
    var sharpPictures = false
    var finishedSetup = false
    /// Show mode: Claude draws and explains, and never acts.
    var showOnly = false
    var instantCommands = true

    init() {}
    /// Missing or unknown values fall back to the default, so an update never loses the rest.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? fallback }
        model = get(.model, .opus); effort = get(.effort, .low); fastMode = get(.fastMode, false); speed = get(.speed, .balanced)
        asksFirst = get(.asksFirst, true); extraBlockedApps = get(.extraBlockedApps, [:]); instructions = get(.instructions, "")
        speaksReplies = get(.speaksReplies, false); listensOnOpen = get(.listensOnOpen, false); shortcut = get(.shortcut, .controlOptionSpace)
        voiceID = get(.voiceID, nil); voicePace = get(.voicePace, .normal); talksOnOpen = get(.talksOnOpen, false)
        allowsMCP = get(.allowsMCP, false); sharpPictures = get(.sharpPictures, false); finishedSetup = get(.finishedSetup, false)
        showOnly = get(.showOnly, false); instantCommands = get(.instantCommands, true)
    }

    private static let key = "prefs"
    static func load() -> Prefs {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Prefs.self, from: $0) } ?? Prefs()
    }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) } }

    var blockedApps: Set<String> { SafetyPolicy.defaultBlockedApps.union(extraBlockedApps.keys.map { $0.lowercased() }) }
    var policy: SafetyPolicy { SafetyPolicy(blockedApps: blockedApps, asksBeforeRiskyActions: asksFirst, showOnly: showOnly) }
    var flight: FlightConfig {
        var c = FlightConfig()
        c.model = model; c.effort = effort; c.fastMode = fastMode && model.hasFastMode
        c.customInstructions = instructions; c.policy = policy; c.instantCommands = instantCommands
        return c
    }
    var engine: Engine.Options {
        var o = Engine.Options()
        o.speed = speed; o.blockedApps = blockedApps; o.longEdge = sharpPictures ? 1920 : 1366
        return o
    }
}
