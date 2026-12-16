import Foundation

public struct Modifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = Modifiers(rawValue: 1)
    public static let shift = Modifiers(rawValue: 2)
    public static let option = Modifiers(rawValue: 4)
    public static let control = Modifiers(rawValue: 8)
    public static let function = Modifiers(rawValue: 16)

    static func named(_ raw: String) -> Modifiers? {
        switch raw.lowercased() {
        // "super" is the toolset's name for the platform key, which is Command on a Mac.
        case "cmd", "command", "super", "super_l", "super_r", "meta", "win", "⌘": return .command
        case "shift", "shift_l", "shift_r", "⇧": return .shift
        case "alt", "alt_l", "alt_r", "option", "opt", "⌥": return .option
        case "ctrl", "control", "control_l", "control_r", "⌃": return .control
        case "fn", "function": return .function
        default: return nil
        }
    }

    public static func parse(_ text: String?) throws -> Modifiers {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var result: Modifiers = []
        for part in text.split(separator: "+") {
            guard let m = named(part.trimmingCharacters(in: .whitespaces)) else {
                throw ActionError.invalid("Unknown modifier \"\(part)\".")
            }
            result.insert(m)
        }
        return result
    }

    public var symbols: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "")
            + (contains(.shift) ? "⇧" : "") + (contains(.command) ? "⌘" : "")
    }
}

/// A key press such as "cmd+shift+t" or "Return".
public struct KeyChord: Sendable, Equatable {
    public enum Key: Sendable, Equatable {
        case code(UInt16, name: String)
        case character(Character)
        /// Only modifiers, as in holding Shift.
        case none
    }

    public var key: Key
    public var modifiers: Modifiers

    public init(key: Key, modifiers: Modifiers = []) { self.key = key; self.modifiers = modifiers }

    static let special: [String: (UInt16, String)] = {
        var t: [String: (UInt16, String)] = [
            "return": (36, "Return"), "enter": (36, "Return"), "kp_enter": (76, "Enter"),
            "tab": (48, "Tab"), "space": (49, "Space"),
            "backspace": (51, "Delete"), "delete": (117, "Forward Delete"), "forwarddelete": (117, "Forward Delete"),
            "escape": (53, "Escape"), "esc": (53, "Escape"),
            "left": (123, "Left"), "right": (124, "Right"), "down": (125, "Down"), "up": (126, "Up"),
            "home": (115, "Home"), "end": (119, "End"),
            "page_up": (116, "Page Up"), "pageup": (116, "Page Up"), "prior": (116, "Page Up"),
            "page_down": (121, "Page Down"), "pagedown": (121, "Page Down"), "next": (121, "Page Down"),
            "caps_lock": (57, "Caps Lock"), "help": (114, "Help"),
            "volumeup": (72, "Volume Up"), "volumedown": (73, "Volume Down"), "mute": (74, "Mute"),
        ]
        let f: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (i, code) in f.enumerated() { t["f\(i + 1)"] = (code, "F\(i + 1)") }
        for (name, symbol) in ["arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down"] {
            t[name] = t[symbol]
        }
        return t
    }()

    static let named: [String: Character] = [
        "minus": "-", "plus": "+", "equal": "=", "comma": ",", "period": ".", "slash": "/", "backslash": "\\",
        "semicolon": ";", "apostrophe": "'", "quote": "'", "grave": "`", "bracketleft": "[", "bracketright": "]",
        "underscore": "_", "question": "?", "exclam": "!", "at": "@", "numbersign": "#", "dollar": "$",
        "percent": "%", "asciicircum": "^", "ampersand": "&", "asterisk": "*", "parenleft": "(", "parenright": ")",
        "colon": ":", "quotedbl": "\"", "less": "<", "greater": ">", "bar": "|", "asciitilde": "~",
    ]

    public static func parse(_ text: String) throws -> KeyChord {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw ActionError.invalid("Empty key.") }
        var parts: [String]
        if trimmed == "+" { parts = ["+"] }
        else if trimmed.hasSuffix("++") { parts = trimmed.dropLast(2).split(separator: "+").map(String.init) + ["+"] }
        else { parts = trimmed.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) } }

        var modifiers: Modifiers = []
        var key = Key.none
        for (i, part) in parts.enumerated() {
            if let m = Modifiers.named(part) { modifiers.insert(m); continue }
            guard i == parts.count - 1 else { throw ActionError.invalid("Unknown key \"\(text)\".") }
            if let (code, name) = special[part.lowercased()] { key = .code(code, name: name) }
            else if let c = named[part.lowercased()] { key = .character(c) }
            else if part.count == 1 { key = .character(Character(part)) }
            else { throw ActionError.invalid("Unknown key \"\(part)\".") }
        }
        return KeyChord(key: key, modifiers: modifiers)
    }

    public var isReturn: Bool {
        if case .code(let code, _) = key { return code == 36 || code == 76 }
        return false
    }
    public var isBackwardDelete: Bool { if case .code(51, _) = key { return true }; return false }

    public var label: String {
        switch key {
        case .code(_, let name): return modifiers.symbols + name
        case .character(let c): return modifiers.symbols + String(c).uppercased()
        case .none: return modifiers.symbols
        }
    }
}
