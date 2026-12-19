import Foundation

public enum FlightEvent: Sendable, Equatable {
    case started(String)
    case status(String)
    /// Claude's words, as they arrive.
    case say(String)
    /// A new stretch of words starts; the panel replaces the previous one.
    case newLine
    case finished(String)
    case stopped
    case failed(String)
    case usage(TokenUsage)
    /// Seconds from sending the picture to the first action on the Mac.
    case firstAction(Double)
}

/// How a message reached us.
public enum Manner: Sendable, Equatable {
    case typed
    /// Spoken in a live conversation. `cutOff` is what they had heard of Claude's words, if they talked over them.
    case spoken(cutOff: String? = nil)

    func wrap(_ text: String) -> String {
        switch self {
        case .typed: return "The person says: " + text
        case .spoken(nil): return "The person says, out loud: " + text
        case .spoken(let heard?):
            return "The person cut in while you were speaking. They had heard "
                + (heard.isEmpty ? "nothing yet" : "up to “…\(heard.suffix(160))”") + ". They say, out loud: " + text
        }
    }
}

/// A running conversation with Claude about this Mac.
///
/// `submit` either starts a request or steers the one in progress. History is only ever added to:
/// Claude's thinking is tied to the exact earlier messages, and the prompt cache depends on them too.
public actor Flight {
    private let client: any ModelClient
    private let cockpit: any Cockpit
    private let emit: @Sendable (FlightEvent) -> Void
    private var config: FlightConfig
    private let refusals: Refusals

    private var history: [JSONValue] = []
    private var pictures = 0
    private var recap: [String] = []
    private var pendingText: [(text: String, how: Manner)] = []
    private var pendingTypingNotice: String?
    private var loop: Task<Void, Never>?
    private var reader: Task<MessageAssembler, any Error>?
    private var runner: BatchRunner?
    private var progress: Progress?
    private var isHolding = false
    private var stopping = false
    private var total = TokenUsage()

    /// Pictures kept in one conversation before a new request starts a fresh one with a short recap.
    static let picturesPerConversation = 60
    static let steered = "Not executed: the person sent a new message. Read it before going on."

    public init(client: any ModelClient, cockpit: any Cockpit, config: FlightConfig = FlightConfig(),
                refusals: Refusals = Refusals(), emit: @escaping @Sendable (FlightEvent) -> Void) {
        self.client = client; self.cockpit = cockpit; self.config = config; self.refusals = refusals; self.emit = emit
    }

    public var isBusy: Bool { loop != nil }
    public var messages: [JSONValue] { history }

    /// Model, effort and instructions are part of what Claude's thinking is tied to, so changing them
    /// starts a fresh conversation at the next request.
    public func update(_ new: FlightConfig) {
        guard new != config else { return }
        let sameConversation = new.model == config.model && new.customInstructions == config.customInstructions
        config = new
        if !sameConversation, loop == nil { startFresh() }
        else if !sameConversation { pictures = .max }  // after the current request
    }

    public func reset() async { await stop(); history = []; pictures = 0; recap = []; pendingTypingNotice = nil; total = TokenUsage() }

    private func startFresh() { history = []; pictures = 0 }

    public func submit(_ text: String, _ how: Manner = .typed) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        pendingText.append((text, how))
        progress?.silence()  // nothing more from a reply that no longer fits
        emit(.started(text))
        if loop != nil {
            await runner?.halt(Self.steered)
            reader?.cancel()
            return
        }
        stopping = false
        loop = Task { await self.fly() }
    }

    public func stop() async {
        guard let loop else { return }
        stopping = true
        pendingText = []
        progress?.silence()
        await runner?.halt("Stopped by the person.")
        reader?.cancel()
        loop.cancel()
        await loop.value
    }

    /// While someone is talking, no new step starts: what they say may change it.
    public func hold(_ on: Bool) async {
        isHolding = on
        await runner?.hold(on)
    }

    /// For tests and callers that need to know when the current request ends.
    public func waitUntilIdle() async { await loop?.value }

    private func fly() async {
        var ending: FlightEvent = .stopped
        repeat {
            do { ending = try await request() }
            catch is CancellationError { ending = .stopped }
            catch let e as ModelError { ending = .failed(e.friendly) }
            catch let e as ActionError { ending = .failed(e.message) }
            catch { ending = .failed(error.localizedDescription) }
            if case .failed = ending { pendingText = [] }
        } while !stopping && !pendingText.isEmpty
        await cockpit.releaseEverything()
        loop = nil; reader = nil; runner = nil
        emit(ending)
    }

    private func request() async throws -> FlightEvent {
        if pictures >= Self.picturesPerConversation { startFresh() }
        emit(.status("Looking"))
        await cockpit.waitForHandsOff()
        var snapshot = try await cockpit.snapshot(settled: false)
        appendPerson(with: snapshot)

        var turns = 0
        while true {
            try Task.checkCancellation()
            turns += 1
            if turns > config.turnLimit {
                return .finished("This is taking a while, so I’ve paused. Say “keep going” if you want me to continue.")
            }
            let sentAt = ContinuousClock.now
            let turn = try await think(about: snapshot)
            if let first = turn.firstActionAt { emit(.firstAction((first - sentAt).seconds)) }
            total = total + turn.message.usage
            emit(.usage(total))

            let content = turn.message.content
            if !content.isEmpty { history.append(["role": "assistant", "content": .array(content)]) }
            if stopping {
                // Keep the history valid: every tool call needs an answer, even after a stop.
                appendResults(turn.outcomes, snapshot: nil)
                throw CancellationError()
            }

            if turn.message.stopReason == "refusal", pendingText.isEmpty {
                // A declined reply cannot be continued from, so the next request starts clean.
                startFresh()
                return .finished("Claude can’t help with that one.")
            }
            if pendingTypingNotice != nil, pendingText.isEmpty {
                // A stream can end without a final tool block or a transport error.
                appendResults(turn.outcomes, snapshot: nil)
                return .failed("The reply ended during typing. Check the app before trying again.")
            }
            let words = Self.words(in: content)
            if turn.outcomes.isEmpty && pendingText.isEmpty {
                remember(words)
                return .finished(words.isEmpty ? "Done." : words)
            }

            emit(.status(turn.handsOn ? "You’ve got the mouse" : "Looking"))
            await cockpit.waitForHandsOff()
            do {
                if stopping { throw CancellationError() }
                snapshot = try await cockpit.snapshot(settled: true)
            } catch {
                // The assistant's tool calls are already in history. Keep their actual results even without a new picture.
                appendResults(turn.outcomes, snapshot: nil)
                throw error
            }
            if turn.outcomes.isEmpty { appendPerson(with: snapshot) }
            else { appendResults(turn.outcomes, snapshot: snapshot) }
        }
    }

    private struct Turn: Sendable {
        var message: MessageAssembler
        var outcomes: [ToolOutcome]
        var firstActionAt: ContinuousClock.Instant?
        var handsOn: Bool
    }

    /// One reply. Its actions run while it streams.
    private func think(about snapshot: Snapshot) async throws -> Turn {
        let emit = self.emit
        let runner = BatchRunner(cockpit: cockpit, policy: config.policy, snapshot: snapshot, refusals: refusals) { emit(.status($0)) }
        self.runner = runner
        if isHolding { await runner.hold(true) }
        let (items, feed) = AsyncStream<BatchItem>.makeStream()
        let actions = Task { await runner.run(items) }
        let request = ModelRequest.build(config: config, messages: history)
        emit(.status("Thinking"))

        let message: MessageAssembler
        do { message = try await readWithRetries(request, feed: feed) }
        catch {
            await runner.halt("Not executed: the connection to Claude was lost.")
            feed.finish()
            _ = await actions.value
            pendingTypingNotice = await runner.unreportedTyping(discardingResults: true)
            throw error
        }
        feed.finish()
        let outcomes = await actions.value
        pendingTypingNotice = await runner.unreportedTyping(discardingResults: false)
        let handsOn = outcomes.contains { $0.personTookOver }
        return Turn(message: message, outcomes: outcomes, firstActionAt: await runner.firstActionAt, handsOn: handsOn)
    }

    private func readWithRetries(_ request: ModelRequest, feed: AsyncStream<BatchItem>.Continuation) async throws -> MessageAssembler {
        var attempt = 0
        while true {
            let progress = Progress()
            self.progress = progress
            let client = self.client, emit = self.emit
            let task = Task { () throws -> MessageAssembler in
                var message = MessageAssembler()
                var spoke = false
                do {
                    for try await event in client.stream(request) {
                        for output in try message.apply(event) {
                            progress.begin()
                            switch output {
                            case .text(let t), .note(let t):
                                progress.unlessSilenced {
                                    if !spoke { emit(.newLine); spoke = true }
                                    emit(.say(t))
                                }
                            case .pause:
                                if spoke { progress.unlessSilenced { emit(.say("\n")) } }
                            case .typing(let id, let t): feed.yield(.typing(id: id, t))
                            case .call(let c): feed.yield(.call(c))
                            }
                        }
                    }
                } catch is CancellationError {}  // keep the blocks that finished
                return message
            }
            reader = task
            // A message or stop that arrived between replies must cancel this one too.
            if stopping || !pendingText.isEmpty { task.cancel() }
            do { return try await task.value }
            catch let e as ModelError where e.isRetryable && !progress.hasBegun && attempt < 3 && !stopping {
                attempt += 1
                var delay = min(0.6 * pow(2, Double(attempt - 1)), 6)
                if case .api(_, _, _, let after?) = e { delay = min(max(delay, after), 30) }
                emit(.status("Reconnecting"))
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private func appendPerson(with snapshot: Snapshot) {
        var content: [JSONValue] = [Self.image(snapshot.jpeg)]
        var text = snapshot.caption
        if history.isEmpty, !recap.isEmpty {
            text += "\nEarlier in this session: " + recap.suffix(8).joined(separator: " | ")
        }
        content.append(["type": "text", "text": .string(text)])
        content += takePendingText(withPicture: true)
        pictures += 1
        history.append(["role": "user", "content": .array(content)])
    }

    private func appendResults(_ outcomes: [ToolOutcome], snapshot: Snapshot?) {
        guard !outcomes.isEmpty else { return }
        var content: [JSONValue] = []
        for (i, o) in outcomes.enumerated() {
            var parts: [JSONValue] = [["type": "text", "text": .string(o.text)]]
            if let image = o.image { parts.append(Self.image(image)); pictures += 1 }
            // A failed result may only hold text, so its picture goes after the results instead.
            if i == outcomes.count - 1, !o.isError, let snapshot { parts += view(of: snapshot) }
            var result: JSONValue = ["type": "tool_result", "tool_use_id": .string(o.call.id), "content": .array(parts)]
            if let toolset = o.call.toolset { result["toolset_name"] = .string(toolset) }
            if o.isError { result["is_error"] = true }
            content.append(result)
        }
        if outcomes.last?.isError == true, let snapshot { content += view(of: snapshot) }
        content += takePendingText(withPicture: snapshot != nil)
        history.append(["role": "user", "content": .array(content)])
    }

    private func view(of snapshot: Snapshot) -> [JSONValue] {
        pictures += 1
        return [["type": "text", "text": .string("Now: " + snapshot.caption)], Self.image(snapshot.jpeg)]
    }

    private func takePendingText(withPicture: Bool) -> [JSONValue] {
        defer { pendingText = [] }
        var blocks: [JSONValue] = []
        if withPicture, let notice = pendingTypingNotice {
            blocks.append(["type": "text", "text": .string(notice)])
            pendingTypingNotice = nil
        }
        recap += pendingText.map { "person: " + $0.text.prefix(200) }
        blocks += pendingText.map { ["type": "text", "text": .string($0.how.wrap($0.text))] }
        return blocks
    }

    private func remember(_ words: String) { if !words.isEmpty { recap.append("you: " + words.prefix(200)) } }

    static func image(_ jpeg: Data) -> JSONValue {
        ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string(jpeg.base64EncodedString())]]
    }

    static func words(in content: [JSONValue]) -> String {
        content.filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var begun = false, silenced = false
    var hasBegun: Bool { lock.withLock { begun } }
    func begin() { lock.withLock { begun = true } }
    /// Once this returns, nothing more is said: a word that was on its way is out, and no other follows.
    func silence() { lock.withLock { silenced = true } }
    func unlessSilenced(_ say: () -> Void) { lock.withLock { if !silenced { say() } } }
}

extension Duration {
    public var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
