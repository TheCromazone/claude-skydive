import Foundation
import os

/// Numbers and the kinds of steps only: never what is on screen, typed or said.
let log = Logger(subsystem: "dev.claudeskydive.app", category: "claude")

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

    /// The instructions say this too, but in the middle of a task Claude tends to go on working in silence.
    static let answerFirst = "They are waiting to hear you: say a few words back before your next action."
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
    /// About how many bytes the pictures in `history` take up in a request.
    private var weight = 0
    private var recap: [String] = []
    private var pendingText: [(text: String, how: Manner)] = []
    private var pendingTypingNotice: String?
    /// What the app ran by itself since Claude's last reply, for Claude to read with the next picture.
    private var aside: [String] = []
    private var lastInstant: (command: InstantCommand, at: ContinuousClock.Instant)?
    private var loop: Task<Void, Never>?
    private var reader: Task<MessageAssembler, any Error>?
    private var runner: BatchRunner?
    private var progress: Progress?
    private var isHolding = false
    private var stopping = false
    private var total = TokenUsage()

    /// What the API still has of this conversation: everything in `history` before `count`, up to and with its reply `id`.
    private struct Held {
        var id: String, count: Int
        /// The rest of the request, which has to stay the same for as long as the API keeps the conversation.
        var terms: ModelRequest
        /// That reply answered a request with everything in it, sent because the API had lost the conversation.
        var isReplay: Bool
        var at = ContinuousClock.now
        /// A request that went on from here was cut off, so the API may not let another one do the same.
        var isLoose = false
        /// The API keeps a conversation for about five minutes. A refusal before that has another reason.
        var isRecent: Bool { ContinuousClock.now - at < .seconds(240) }
    }
    private var held: Held?
    /// False once the API has shown that it can't keep this conversation.
    private var canBeHeld = true
    /// False once the API has refused to go on from before a reply that was cut off.
    private var canRetake = true
    /// The API lost the conversation sooner than it should have, and nothing has gone on from it since.
    private var wasLost = false

    /// Pictures kept in one conversation before a new request starts a fresh one with a short recap.
    static let picturesPerConversation = 60
    /// Letting the API keep the conversation saves uploading it again, but in live tries on 2026-12-19 its replies then took
    /// about 2 seconds to start, against 0.7 and another 0.17 for each megabyte without. So it only helps a long conversation.
    static let heavy = 6_000_000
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
            && new.policy.showOnly == config.policy.showOnly
        config = new
        if !sameConversation, loop == nil { startFresh() }
        else if !sameConversation { pictures = .max }  // after the current request
    }

    public func reset() async {
        await stop()
        startFresh(); recap = []; aside = []; lastInstant = nil; pendingTypingNotice = nil; total = TokenUsage()
    }

    private func startFresh() { history = []; pictures = 0; weight = 0; held = nil; canBeHeld = true; wasLost = false }

    public func submit(_ text: String, _ how: Manner = .typed) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        progress?.silence()  // nothing more from a reply that no longer fits
        emit(.started(text))
        if loop != nil {
            pendingText.append((text, how))
            await runner?.halt(Self.steered)
            reader?.cancel()
            return
        }
        stopping = false
        // Only a request that starts from rest can be instant. One that arrives mid-task steers Claude instead.
        if let command = instant(text) {
            loop = Task { await self.fly(first: command, said: text, how) }
            return
        }
        pendingText.append((text, how))
        loop = Task { await self.fly() }
    }

    /// The request as something the app can do by itself, if it is one. See `InstantCommand`.
    private func instant(_ text: String) -> InstantCommand? {
        guard config.instantCommands else { return nil }
        let recent = lastInstant.flatMap { ContinuousClock.now - $0.at < InstantCommand.memory ? $0.command : nil }
        return InstantCommand.parse(text, last: recent)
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

    private func fly(first command: InstantCommand? = nil, said: String = "", _ how: Manner = .typed) async {
        var ending: FlightEvent = .stopped
        var needsClaude = true
        if let command {
            if let done = await run(command, said: said, how) {
                ending = done
                if case .failed = ending { pendingText = [] }
                needsClaude = !stopping && !pendingText.isEmpty  // they sent more while it ran
            } else {
                pendingText.insert((said, how), at: 0)  // not one after all
            }
        }
        if needsClaude {
            repeat {
                do { ending = try await request() }
                catch is CancellationError { ending = .stopped }
                catch let e as ModelError { ending = .failed(e.friendly) }
                catch let e as ActionError { ending = .failed(e.message) }
                catch { ending = .failed(error.localizedDescription) }
                if case .failed = ending { pendingText = [] }
            } while !stopping && !pendingText.isEmpty
        }
        await cockpit.releaseEverything()
        loop = nil; reader = nil; runner = nil
        emit(ending)
    }

    /// Runs a request the app understood by itself: no model, and the same checks as any step of Claude's.
    /// Returns nil if it turns out not to be one after all, so that Claude gets it.
    private func run(_ command: InstantCommand, said: String, _ how: Manner) async -> FlightEvent? {
        emit(.status("Looking"))
        await cockpit.waitForHandsOff()
        let snapshot: Snapshot
        do {
            if stopping { throw CancellationError() }
            snapshot = try await cockpit.snapshot(settled: false)
        } catch is CancellationError { return .stopped
        } catch { return .failed((error as? ActionError)?.message ?? error.localizedDescription) }

        let emit = self.emit, began = ContinuousClock.now
        let runner = BatchRunner(cockpit: cockpit, policy: config.policy, snapshot: snapshot, refusals: refusals) { emit(.status($0)) }
        self.runner = runner
        if isHolding { await runner.hold(true) }
        // A stop or a new message may have come while the picture was taken.
        if stopping { await runner.halt("Stopped by the person.") } else if !pendingText.isEmpty { await runner.halt(Self.steered) }
        var point: Point?
        if case .scroll(let d, let n) = command.step {
            // Under the pointer, as a wheel would. If that is our own panel, the middle of the screen instead.
            let under = await cockpit.target(of: .scroll(d, amount: n, at: nil, modifiers: []), on: snapshot)
            if under.bundleID.lowercased() == SafetyPolicy.ownBundleID {
                point = Point(snapshot.mapper.image.width / 2, snapshot.mapper.image.height / 2)
            }
        }
        let (items, feed) = AsyncStream<BatchItem>.makeStream()
        feed.yield(.call(command.call(aimedAt: point)))
        feed.finish()
        let outcome = await runner.run(items).first
        if stopping { return .stopped }
        guard let outcome else { return .failed("Nothing happened.") }
        let words = command.done.isEmpty ? outcome.text : command.done
        if !pendingText.isEmpty {
            // They said more while it ran, so Claude takes it from here, and is told if this was done.
            if !outcome.isError { noteInstant(command, said: said, how, did: words) }
            return .stopped
        }
        guard !outcome.isError else {
            if outcome.personTookOver { return .finished("You’re using the mouse or keyboard, so I left it.") }
            if outcome.declined { return .finished("OK, I left it.") }
            // No such app, address or file: what they meant is for Claude to work out.
            if case .open = command.step, pendingText.isEmpty, !outcome.refused { return nil }
            return .failed(outcome.text)
        }
        if let first = await runner.firstActionAt { emit(.firstAction((first - began).seconds)) }
        noteInstant(command, said: said, how, did: words)
        return .finished(words)
    }

    /// Claude was not there, so it is told with the next picture, and "again" has something to repeat.
    private func noteInstant(_ command: InstantCommand, said: String, _ how: Manner, did words: String) {
        lastInstant = (command, .now)
        recap.append("person: " + said.prefix(200))
        remember(words)
        // If they said it over Claude's voice, Claude also needs to know how much of its answer was heard.
        if case .spoken(_?) = how { aside.append("\(how.wrap(String(said.prefix(200)))) (\(words))") }
        else { aside.append("“\(said.prefix(200))”: \(words)") }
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
            noteHeld(after: turn.message, to: turn.sent)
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
                let began = ContinuousClock.now
                snapshot = try await cockpit.snapshot(settled: true, hurry: !pendingText.isEmpty)
                log.notice("picture taken after \((ContinuousClock.now - began).seconds, format: .fixed(precision: 2)) s")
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
        var sent: ThreadStep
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
        emit(.status("Thinking"))

        let message: MessageAssembler, sent: ThreadStep
        do { (message, sent) = try await readWithRetries(feed: feed) }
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
        return Turn(message: message, sent: sent, outcomes: outcomes, firstActionAt: await runner.firstActionAt, handsOn: handsOn)
    }

    /// What to send: only what is new if the API still has the rest, otherwise all of it.
    private func nextRequest(held allowed: Bool) -> (ModelRequest, ThreadStep) {
        guard allowed, held != nil || weight >= config.keepsFrom else { return (ModelRequest.build(config: config, messages: history), .none) }
        if let held, held.count < history.count, held.terms == terms, canRetake || !held.isLoose {
            let step = ThreadStep.resume(after: held.id)
            return (ModelRequest.build(config: config, messages: Array(history[held.count...]), thread: step), step)
        }
        held = nil
        return (ModelRequest.build(config: config, messages: history, thread: .create), .create)
    }

    private var terms: ModelRequest { ModelRequest.build(config: config, messages: [], thread: .create) }

    /// Call once the reply is in `history`.
    private func noteHeld(after reply: MessageAssembler, to sent: ThreadStep) {
        guard reply.isComplete else { held?.isLoose = true; return }
        guard sent != .none, let id = reply.id, !reply.content.isEmpty, reply.stopReason != "refusal", !reply.isFromFallback else { held = nil; return }
        if sent != .create { wasLost = false }
        held = Held(id: id, count: history.count, terms: terms, isReplay: wasLost)
    }

    /// Whether to send again, with more of the conversation, after the API turned down a request because of what it keeps or not.
    /// It does that before Claude starts, so nothing is said or done twice.
    private func canSendMore(after e: ModelError, to sent: ThreadStep, plain: inout Bool) -> Bool {
        guard sent != .none else { return false }
        switch e {
        case .thread(let code, _):
            log.notice("the API did not go on from the kept conversation: \(code, privacy: .public)")
            if sent == .create || code == "thread_unsupported_request" { plain = true }
            else if let held, held.isRecent {
                // Twice in a row, with everything sent again in between: it can't keep this one.
                if held.isLoose { canRetake = false } else if held.isReplay { plain = true } else { wasLost = true }
            }
            held = nil
            return true
        case .api(400, _, _, _):  // perhaps not about this at all, and then it comes back without it too
            plain = true
            held = nil
            return true
        default: return false
        }
    }

    private func readWithRetries(feed: AsyncStream<BatchItem>.Continuation) async throws -> (MessageAssembler, ThreadStep) {
        var attempt = 0, plain = !canBeHeld
        while true {
            let (request, sent) = nextRequest(held: !plain)
            let began = ContinuousClock.now, new = request.body["messages"]?.array?.count ?? 0, all = history.count
            let progress = Progress()
            self.progress = progress
            let client = self.client, emit = self.emit
            let task = Task { () throws -> MessageAssembler in
                var message = MessageAssembler()
                var spoke = false, firstEvent: Double?, firstWords: Double?
                do {
                    for try await event in client.stream(request) {
                        if firstEvent == nil { firstEvent = (ContinuousClock.now - began).seconds }
                        for output in try message.apply(event) {
                            progress.begin()
                            switch output {
                            case .text(let t), .note(let t):
                                if firstWords == nil { firstWords = (ContinuousClock.now - began).seconds }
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
                let u = message.usage, f = { (s: Double?) in s.map { String(format: "%.2f s", $0) } ?? "none" }
                log.notice("""
                    \(sent == .none || sent == .create ? "all" : "only new", privacy: .public) messages sent, \(new) of \(all): \
                    first event \(f(firstEvent), privacy: .public), first words \(f(firstWords), privacy: .public), \
                    tokens \(u.input) new, \(u.cacheWrite) stored, \(u.cacheRead) from the cache
                    """)
                return message
            }
            reader = task
            // A message or stop that arrived between replies must cancel this one too.
            if stopping || !pendingText.isEmpty { task.cancel() }
            do {
                let message = try await task.value
                if plain { canBeHeld = false }
                return (message, sent)
            }
            catch let e as ModelError {
                if e.mayHaveArrived { held?.isLoose = true }
                guard !progress.hasBegun, !stopping else { throw e }
                if canSendMore(after: e, to: sent, plain: &plain) { continue }
                guard e.isRetryable, attempt < 3 else { throw e }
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
        } else if !aside.isEmpty {
            text += "\nSince your last reply the app ran these simple requests for the person, without you: " + aside.suffix(8).joined(separator: " | ")
        }
        aside = []
        content.append(["type": "text", "text": .string(text)])
        content += takePendingText(withPicture: true)
        count(snapshot.jpeg)
        history.append(["role": "user", "content": .array(content)])
    }

    private func appendResults(_ outcomes: [ToolOutcome], snapshot: Snapshot?) {
        guard !outcomes.isEmpty else { return }
        var content: [JSONValue] = []
        for (i, o) in outcomes.enumerated() {
            var parts: [JSONValue] = [["type": "text", "text": .string(o.text)]]
            if let image = o.image { parts.append(Self.image(image)); count(image) }
            // A failed result may only hold text, so its picture goes after the results instead.
            if i == outcomes.count - 1, !o.isError, let snapshot { parts += view(of: snapshot) }
            var result: JSONValue = ["type": "tool_result", "tool_use_id": .string(o.call.id), "content": .array(parts)]
            if let toolset = o.call.toolset { result["toolset_name"] = .string(toolset) }
            if o.isError { result["is_error"] = true }
            content.append(result)
        }
        if outcomes.last?.isError == true, let snapshot { content += view(of: snapshot) }
        let isSpoken = pendingText.contains { if case .spoken = $0.how { true } else { false } }
        content += takePendingText(withPicture: snapshot != nil)
        if isSpoken { content.append(["type": "text", "text": .string(Manner.answerFirst)]) }
        history.append(["role": "user", "content": .array(content)])
    }

    private func count(_ jpeg: Data) { pictures += 1; weight += jpeg.count * 4 / 3 }

    private func view(of snapshot: Snapshot) -> [JSONValue] {
        count(snapshot.jpeg)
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

    public static func image(_ jpeg: Data) -> JSONValue {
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
