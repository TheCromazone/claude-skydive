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
    var onSettledPicture: (@Sendable () async throws -> Void)?
    var onWaitForHandsOff: (@Sendable () async -> Void)?
    var pictures = 0

    /// How many checks it takes until the person has answered macOS. nil: they never do.
    var accessAfter: Int? = 0
    var afterAccess: TargetInfo?
    private var _checks = 0
    var saysNotNow = false
    func access(to app: TargetInfo) async -> AccessAnswer {
        let n = lock.withLock { () -> Int in _checks += 1; return _checks }
        guard let accessAfter, n > accessAfter else { return .waiting }
        if saysNotNow { return .declined }
        if let afterAccess { info = afterAccess } else { info.needsAccess = false }
        return .allowed
    }
    func doneAsking() async { note("done asking") }
    func requestAccess(to app: TargetInfo) async { note("macOS asks:\(app.appName)") }
    var front: TargetInfo?
    func frontTarget() async -> TargetInfo { front ?? info }
    var panelHasKeyboard = false
    func preparePanel(clearOf p: Point, on snapshot: Snapshot) async -> Bool {
        if panelHasKeyboard { note("yield"); panelHasKeyboard = false }
        return true
    }
    func focusedFrontTarget() async -> TargetInfo { panelHasKeyboard ? TargetInfo() : await frontTarget() }
    var onMovePanel: (@Sendable (FakeMac) -> Bool)?
    func movePanel(clearOf p: Point, on snapshot: Snapshot) async -> Bool { onMovePanel?(self) ?? false }

    /// How many checks it takes until no password field has focus. nil: it keeps focus.
    var hiddenFor: Int? = 0
    private var _looks = 0
    func keysAreHidden() async -> Bool {
        let n = lock.withLock { () -> Int in _looks += 1; return _looks }
        return hiddenFor.map { n <= $0 } ?? true
    }

    /// As on the real Mac: what the person does while nobody watches is not counted, but that the watch ended is.
    private var _watching = true, _lapses = 0
    private var _unwatched: [String] = []
    var isWatching: Bool { lock.withLock { _watching } }
    /// What was done to the Mac while nobody watched for the person.
    var unwatched: [String] { lock.withLock { _unwatched } }
    func touch() { lock.withLock { if _watching { _hands += 1 } } }
    func watch() { lock.withLock { _watching = true } }
    func stopWatching() { lock.withLock { _watching = false; _hands += 1; _lapses += 1 } }
    func startWatching() async { watch() }
    func watchMark() async -> Int? { lock.withLock { _watching ? _lapses : nil } }
    private func act(_ s: String) { note(s); lock.withLock { if !_watching { _unwatched.append(s) } } }
    /// Each runs once, at the start of the next review, zoom or question.
    var onReview: (@Sendable () async -> Void)?
    var onZoom: (@Sendable () async -> Void)?
    var onApprove: (@Sendable () async -> Void)?

    /// The screen has changed and come to rest this long after the start of a wait. nil: never.
    var arrivesAfter: Duration?
    func hasArrived(since start: ContinuousClock.Instant) async -> Bool { arrivesAfter.map { ContinuousClock.now - start >= $0 } ?? false }
    func snapshot(settled: Bool, hurry: Bool) async throws -> Snapshot {
        if hurry { note("hurry") }
        return try await snapshot(settled: settled)
    }
    func snapshot(settled: Bool) async throws -> Snapshot {
        let n = lock.withLock { () -> Int in pictures += 1; return pictures }
        note("look\(settled ? " settled" : "")")
        let watch = await watchMark()
        if settled { try await onSettledPicture?() }
        return Snapshot(jpeg: Data("jpeg\(n)".utf8), mapper: DisplayMapper(image: Size(1000, 600), display: Rect(0, 0, 2000, 1200)), appName: info.appName, watch: watch)
    }
    func zoom(_ region: Rect, on snapshot: Snapshot) async throws -> Data {
        note("zoom")
        let now = onZoom; onZoom = nil
        await now?()
        return Data("zoom".utf8)
    }
    func target(of action: ComputerAction, on snapshot: Snapshot) async -> TargetInfo {
        let now = onReview; onReview = nil
        await now?()
        return infoFor?(action) ?? info
    }
    /// Runs when the pointer arrives, before the button goes down.
    var onAim: (@Sendable (FakeMac) -> Void)?
    func aim(at p: Point, on snapshot: Snapshot) async throws { onAim?(self) }
    func perform(_ action: ComputerAction, on snapshot: Snapshot) async throws -> String {
        let s = Self.describe(action)
        act(s)
        if delay > .zero { try await Task.sleep(for: delay) }
        await onPerform?(s)
        if s == failOn { throw ActionError.failed("It broke.") }
        return "OK"
    }
    func type(_ text: String) async throws {
        let s = "type:\(text)"
        act(s)
        await onPerform?(s)
        if s == failOn { throw ActionError.failed("Typing failed.") }
    }
    func releaseEverything() async { note("release") }
    func draw(_ drawing: Drawing, on snapshot: Snapshot) async { note("draw:\(drawing.shapes.count)") }
    func open(_ what: String) async throws -> String {
        if "open:\(what)" == failOn { throw ActionError.failed("There is no app called “\(what)” on this Mac.") }
        act("open:\(what)")
        return "\(what) is in front."
    }
    func outline(on snapshot: Snapshot) async -> String { note("outline"); return "Button [1, 2] \"OK\"" }
    var onSwitch: (@Sendable () async throws -> Void)?
    func switchDisplay(to index: Int) async throws { note("display:\(index)"); try await onSwitch?() }
    func approve(_ request: ApprovalRequest) async -> Bool {
        note("ask:\(request.question)")
        let now = onApprove; onApprove = nil
        await now?()
        return answer
    }
    func handsOnCount() async -> Int { lock.withLock { _hands } }
    func waitForHandsOff() async { watch(); await onWaitForHandsOff?() }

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
        case waitFor(AsyncStream<Void>)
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
                        case .waitFor(let signal): for await _ in signal { break }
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
