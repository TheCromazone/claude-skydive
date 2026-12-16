import Foundation
@testable import SkydiveCore

final class FakeMac: Cockpit, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    private var _hands = 0
    var log: [String] { lock.withLock { _log } }
    func note(_ s: String) { lock.withLock { _log.append(s) } }

    var info = TargetInfo(appName: "Notes", bundleID: "com.apple.Notes", role: "AXTextArea")
    var infoFor: (@Sendable (ComputerAction) -> TargetInfo)?
    var answer = true
    var failOn: String?
    var delay: Duration = .zero
    var onPerform: (@Sendable (String) async -> Void)?
    var pictures = 0

    /// How many checks it takes until the person has answered macOS. nil: they never do.
    var accessAfter: Int? = 0
    private var _checks = 0
    func hasAccess(to app: TargetInfo) async -> Bool {
        let n = lock.withLock { () -> Int in _checks += 1; return _checks }
        guard let accessAfter, n > accessAfter else { return false }
        info.needsAccess = false
        return true
    }
    func requestAccess(to app: TargetInfo) async { note("macOS asks:\(app.appName)") }
    func frontTarget() async -> TargetInfo { info }

    /// How many checks it takes until no password field has focus. nil: it keeps focus.
    var hiddenFor: Int? = 0
    private var _looks = 0
    func keysAreHidden() async -> Bool {
        let n = lock.withLock { () -> Int in _looks += 1; return _looks }
        return hiddenFor.map { n <= $0 } ?? true
    }

    func touch() { lock.withLock { _hands += 1 } }

    func snapshot(settled: Bool) async throws -> Snapshot {
        let n = lock.withLock { () -> Int in pictures += 1; return pictures }
        note("look\(settled ? " settled" : "")")
        return Snapshot(jpeg: Data("jpeg\(n)".utf8), mapper: DisplayMapper(image: Size(1000, 600), display: Rect(0, 0, 2000, 1200)), appName: info.appName)
    }
    func zoom(_ region: Rect, on snapshot: Snapshot) async throws -> Data { note("zoom"); return Data("zoom".utf8) }
    func target(of action: ComputerAction, on snapshot: Snapshot) async -> TargetInfo { infoFor?(action) ?? info }
    func perform(_ action: ComputerAction, on snapshot: Snapshot) async throws -> String {
        let s = Self.describe(action)
        note(s)
        if delay > .zero { try await Task.sleep(for: delay) }
        await onPerform?(s)
        if s == failOn { throw ActionError.failed("It broke.") }
        return "OK"
    }
    func type(_ text: String) async throws { note("type:\(text)"); await onPerform?("type:\(text)") }
    func releaseEverything() async { note("release") }
    func draw(_ drawing: Drawing, on snapshot: Snapshot) async { note("draw:\(drawing.shapes.count)") }
    func open(_ what: String) async throws -> String { note("open:\(what)"); return "\(what) is in front." }
    func outline(on snapshot: Snapshot) async -> String { "Button [1, 2] \"OK\"" }
    func switchDisplay(to index: Int) async throws { note("display:\(index)") }
    func approve(_ request: ApprovalRequest) async -> Bool { note("ask:\(request.question)"); return answer }
    func handsOnCount() async -> Int { lock.withLock { _hands } }
    func waitForHandsOff() async {}

    static func describe(_ a: ComputerAction) -> String {
        switch a {
        case .click(let b, let n, let p, _): return "\(b.rawValue)x\(n)" + (p.map { "@\(Int($0.x)),\(Int($0.y))" } ?? "")
        case .key(let k, let n): return "key:\(k.label)x\(n)"
        case .wait: return "wait"
        default: return "\(a)"
        }
    }
}

/// Plays back scripted replies as stream events.
final class FakeClaude: ModelClient, @unchecked Sendable {
    enum Step: Sendable {
        case event(JSONValue)
        case pause(Duration)
        case fail(ModelError)
        case hang
    }
    private let lock = NSLock()
    private var replies: [[Step]]
    private(set) var requests: [ModelRequest] = []
    init(_ replies: [[Step]]) { self.replies = replies }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<JSONValue, any Error> {
        let steps = lock.withLock { () -> [Step] in
            requests.append(request)
            return replies.isEmpty ? Self.reply([Self.text("Done.")]) : replies.removeFirst()
        }
        return AsyncThrowingStream { c in
            let t = Task {
                do {
                    for s in steps {
                        switch s {
                        case .event(let e): c.yield(e)
                        case .pause(let d): try await Task.sleep(for: d)
                        case .fail(let e): c.finish(throwing: e); return
                        case .hang: try await Task.sleep(for: .seconds(60))
                        }
                    }
                    c.finish()
                } catch { c.finish(throwing: CancellationError()) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }

    typealias Block = (JSONValue, [JSONValue])
    static func text(_ t: String) -> Block {
        (["type": "text", "text": ""], [["type": "text_delta", "text": .string(t)]])
    }
    static func thinking() -> Block {
        (["type": "thinking", "thinking": "", "signature": ""], [["type": "signature_delta", "signature": "sig"]])
    }
    static func computer(_ id: String, _ name: String, _ input: JSONValue, pieces: Int = 3) -> Block {
        let json = String(decoding: try! input.encoded(), as: UTF8.self)
        let size = max(1, json.count / pieces)
        var deltas: [JSONValue] = []
        var rest = Substring(json)
        while !rest.isEmpty {
            deltas.append(["type": "input_json_delta", "partial_json": .string(String(rest.prefix(size)))])
            rest = rest.dropFirst(size)
        }
        return (["type": "tool_use", "id": .string(id), "name": .string(name), "toolset_name": "computer", "input": [:]], deltas)
    }
    static func own(_ id: String, _ name: String, _ input: JSONValue) -> Block {
        (["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]],
         [["type": "input_json_delta", "partial_json": .string(String(decoding: try! input.encoded(), as: UTF8.self))]])
    }
    static func events(_ b: Block, _ i: Int) -> [Step] {
        [.event(["type": "content_block_start", "index": .int(i), "content_block": b.0])]
            + b.1.map { .event(["type": "content_block_delta", "index": .int(i), "delta": $0]) }
            + [.event(["type": "content_block_stop", "index": .int(i)])]
    }
    static let start: Step = .event(["type": "message_start", "message": ["usage": ["input_tokens": 100, "output_tokens": 1]]])
    static func end(_ reason: String) -> [Step] {
        [.event(["type": "message_delta", "delta": ["stop_reason": .string(reason)], "usage": ["output_tokens": 20]]), .event(["type": "message_stop"])]
    }
    static func reply(_ blocks: [Block], gap: Duration = .zero) -> [Step] {
        var s = [start]
        for (i, b) in blocks.enumerated() { s += events(b, i); if gap > .zero { s.append(.pause(gap)) } }
        return s + end(blocks.contains { $0.0["type"]?.string == "tool_use" } ? "tool_use" : "end_turn")
    }
}

final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [FlightEvent] = []
    func add(_ e: FlightEvent) { lock.withLock { list.append(e) } }
    var all: [FlightEvent] { lock.withLock { list } }
    var said: String { all.compactMap { if case .say(let t) = $0 { return t }; return nil }.joined() }
    var ending: FlightEvent? { all.last }
}

/// The rules the API enforces on a conversation. Every request the engine sends must pass.
func historyProblem(_ messages: [JSONValue]) -> String? {
    guard messages.first?["role"]?.string == "user" else { return "must start with the person" }
    var open: [String: JSONValue] = [:]
    for (n, m) in messages.enumerated() {
        let content = m["content"]?.array ?? []
        if content.isEmpty { return "message \(n) is empty" }
        if m["role"]?.string == "assistant" {
            if !open.isEmpty { return "unanswered tool calls before message \(n)" }
            for b in content where b["type"]?.string == "tool_use" { open[b["id"]!.string!] = b }
            if content.allSatisfy({ $0["type"]?.string == "thinking" }) { return "message \(n) is only thinking" }
        } else {
            let results = content.filter { $0["type"]?.string == "tool_result" }
            if !open.isEmpty, content.prefix(results.count).contains(where: { $0["type"]?.string != "tool_result" }) { return "results must come first in \(n)" }
            for r in results {
                guard let call = open.removeValue(forKey: r["tool_use_id"]!.string!) else { return "result without a call in \(n)" }
                if r["toolset_name"] != call["toolset_name"] { return "toolset_name missing in \(n)" }
                if r["is_error"] == true, r["content"]!.array!.contains(where: { $0["type"]?.string == "image" }) { return "failed result with a picture in \(n)" }
            }
            if !open.isEmpty { return "message \(n) leaves calls unanswered" }
        }
        for b in content where b["type"]?.string == "text" && (b["text"]?.string ?? "").isEmpty { return "blank text in \(n)" }
    }
    return messages.last?["role"]?.string == "user" ? nil : "must end with the person"
}
