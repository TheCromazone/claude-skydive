import Foundation

/// A request the app can carry out without a model, because its words say exactly what to do.
///
/// Only a whole request that is one of these counts. Anything longer or less certain goes to Claude: a wrong guess
/// here would act on the Mac without anyone having thought about it. For the same reason no named form types text,
/// closes a window, quits an app or undoes anything; "press" sends exactly the keys it names; and "open" is tried only
/// for what looks like an app, a web address or a path.
public struct InstantCommand: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        case scroll(ScrollDirection, amount: Int)
        /// A chord that `KeyChord.parse` accepts, such as "cmd+t".
        case key(String)
        case open(String)
        case clearDrawings
    }
    public var step: Step
    /// What the person is told once it has run. Empty: the Mac's own answer is used.
    public var done: String

    /// How long "again" still means the command before it.
    public static let memory = Duration.seconds(60)
    static let usual = 10, little = 4, lot = 30
    static let callID = "instant"

    /// Whole requests that are one key press.
    static let shortcuts: [String: String] = [
        "next tab": "ctrl+tab", "previous tab": "ctrl+shift+tab", "new tab": "cmd+t", "new window": "cmd+n",
        "zoom in": "cmd+equal", "zoom out": "cmd+minus", "actual size": "cmd+0", "reset zoom": "cmd+0",
        "page down": "page_down", "page up": "page_up",
        "reload": "cmd+r", "reload page": "cmd+r", "reload the page": "cmd+r", "refresh page": "cmd+r", "refresh the page": "cmd+r",
        "full screen": "ctrl+cmd+f", "toggle full screen": "ctrl+cmd+f",
    ]
    /// Endings that name a file rather than a web address, even where a country or a company uses the same letters.
    static let fileEndings: Set<String> = [
        "app", "pdf", "txt", "rtf", "md", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "csv", "json", "xml",
        "html", "htm", "png", "jpg", "jpeg", "gif", "heic", "svg", "mov", "mp4", "mp3", "wav", "zip", "dmg", "pkg", "log", "plist",
        "swift", "py", "js", "ts", "sh", "c", "h", "yml", "yaml", "toml",
    ]

    /// `last` is the instant command before this one, if it was recent enough for "again" to mean it.
    public static func parse(_ text: String, last: InstantCommand? = nil) -> InstantCommand? {
        let said = tidy(text)
        let words = said.lowercased().split(separator: " ").map(String.init)
        guard let first = words.first, words.count <= 8 else { return nil }
        let rest = Array(words.dropFirst()), all = words.joined(separator: " ")

        if let chord = shortcuts[all] { return key(chord) }
        switch all {
        case "again", "repeat", "do it again", "do that again", "once more", "one more time", "same again": return last
        case "more", "a bit more", "a little more":
            guard case .scroll(let d, let n) = last?.step else { return nil }
            return scroll(d, all == "more" ? n : max(n / 2, 1))
        case "clear drawings", "clear the drawings", "remove drawings", "remove the drawings":
            return InstantCommand(step: .clearDrawings, done: "Cleared the drawings.")
        case "scroll to top", "scroll to the top": return key("home", done: "Scrolled to the top.")
        case "scroll to bottom", "scroll to the bottom": return key("end", done: "Scrolled to the bottom.")
        default: break
        }
        switch first {
        case "scroll":
            guard let d = rest.first.flatMap(ScrollDirection.init(rawValue:)) else { return nil }
            switch rest.dropFirst().joined(separator: " ") {
            case "": return scroll(d, usual)
            case "a bit", "a little", "a little bit", "slightly": return scroll(d, little)
            case "a lot", "far": return scroll(d, lot)
            case let n: return Int(n).flatMap { $0 > 0 ? scroll(d, min($0, 50)) : nil }
            }
        case "press": return press(rest)
        case "open": return open(String(said.dropFirst(first.count)).trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Whether these words could run without a model. "Again" counts, though only the flight knows if there is anything to repeat.
    public static func mayBeOne(_ text: String) -> Bool {
        parse(text, last: InstantCommand(step: .clearDrawings, done: "")) != nil
    }

    /// The step as a call for `BatchRunner`, so that it passes every check one of Claude's steps does.
    /// `point` is where a scroll goes; nil leaves it under the pointer.
    func call(aimedAt point: Point? = nil) -> ToolCall {
        switch step {
        case .scroll(let d, let n):
            var input: JSONValue = ["scroll_direction": .string(d.rawValue), "scroll_amount": .int(n)]
            if let point { input["coordinate"] = [.double(point.x), .double(point.y)] }
            return ToolCall(id: Self.callID, name: "scroll", toolset: "computer", input: input)
        case .key(let chord): return ToolCall(id: Self.callID, name: "key", toolset: "computer", input: ["text": .string(chord)])
        case .open(let target): return ToolCall(id: Self.callID, name: "open", input: ["target": .string(target)])
        case .clearDrawings: return ToolCall(id: Self.callID, name: "draw", input: ["clear": true])
        }
    }

    private static func scroll(_ d: ScrollDirection, _ amount: Int) -> InstantCommand {
        InstantCommand(step: .scroll(d, amount: amount), done: "Scrolled \(d.rawValue).")
    }

    private static func key(_ chord: String, done: String? = nil) -> InstantCommand? {
        guard let k = try? KeyChord.parse(chord), k.key != .none else { return nil }
        return InstantCommand(step: .key(chord), done: done ?? "Pressed \(k.label).")
    }

    /// "press cmd+shift+t", or the way it is spoken: "press command shift t", "press the escape key".
    private static func press(_ words: [String]) -> InstantCommand? {
        var words = words
        if words.first == "the" { words.removeFirst() }
        if words.count > 1, words.last == "key" { words.removeLast() }
        guard !words.isEmpty else { return nil }
        if words.count == 1 { return key(words[0]) }
        let held = words.prefix { Modifiers.named($0) != nil }
        let named = words.dropFirst(held.count)
        guard (1...2).contains(named.count) else { return nil }
        return key((held + [named.joined(separator: "_")]).joined(separator: "+"))
    }

    /// The target keeps the person's own capitals, because a path or an address can depend on them.
    private static func open(_ what: String) -> InstantCommand? {
        var target = what
        let low = target.lowercased()
        if low.hasPrefix("the "), low.hasSuffix(" app") { target = String(target.dropFirst(4).dropLast(4)) }
        else if low.hasSuffix(" app") { target = String(target.dropLast(4)) }
        target = target.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty, target.count <= 200 else { return nil }
        let go = InstantCommand(step: .open(target), done: "")
        if target.hasPrefix("/") || target.hasPrefix("~") { return go }
        if target.contains(":") {
            let t = target.lowercased()
            return (t.hasPrefix("https://") || t.hasPrefix("http://")) && !target.contains(" ") ? go : nil
        }
        if target.contains(".") {
            // "example.com/page": an address only if it ends the way addresses do, not the way files do.
            guard !target.contains(" "), let host = target.split(separator: "/").first,
                  let end = host.split(separator: ".", omittingEmptySubsequences: false).last?.lowercased(), host.first != ".",
                  end.count >= 2, end.allSatisfy({ $0.isLetter && $0.isASCII }), !fileEndings.contains(end) else { return nil }
            return go
        }
        // An app's name: a few plain words. Whether there is such an app is found out on the Mac; if not, Claude gets the request.
        let name = target.split(separator: " ")
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -+&'’"))
        guard name.count <= 4, target.unicodeScalars.allSatisfy(plain.contains),
              name.allSatisfy({ !["and", "then", "to", "for", "with", "my", "this", "that", "it", "a", "an", "in", "on", "from"].contains($0.lowercased()) })
        else { return nil }
        return go
    }

    /// Lower-level tidying shared by every form: outer spaces, a closing full stop from dictation, and "please".
    static func tidy(_ text: String) -> String {
        var t = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let c = t.last, ".!?".contains(c) { t.removeLast() }
        if t.lowercased().hasPrefix("please ") { t = String(t.dropFirst(7)) }
        if t.lowercased().hasSuffix(" please") { t = String(t.dropLast(7)) }
        return t.trimmingCharacters(in: .whitespaces)
    }
}
