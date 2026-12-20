import Foundation
import os

public enum BatchItem: Sendable {
    case typing(id: String, String)
    case call(ToolCall)
}

public struct ToolOutcome: Sendable, Equatable {
    public var call: ToolCall
    public var text: String
    public var isError: Bool
    public var image: Data?
    var personTookOver = false
    /// The person answered no to a question about this step.
    var declined = false
    /// A rule refused it. Trying another way would not help.
    var refused = false
}

/// Runs one reply's actions in order, as they arrive, while the reply is still being written.
///
/// Rules: one at a time; the first failure skips everything after it; held keys and buttons are
/// always let go after a failure; if the person touches the mouse or keyboard, the rest is skipped.
public actor BatchRunner {
    public typealias Status = @Sendable (String) -> Void

    private let cockpit: any Cockpit
    private let policy: SafetyPolicy
    private let snapshot: Snapshot
    private let status: Status
    private let patience: Duration
    private let refusals: Refusals, requester: Requester
    private var handsOn = 0
    private var haltReason: String?
    private var heldSince: ContinuousClock.Instant?
    private var typed: [String: String] = [:]
    private var typingTarget: [String: TargetInfo] = [:]
    private var deferredTyping: Set<String> = []
    public private(set) var outcomes: [ToolOutcome] = []
    public private(set) var firstActionAt: ContinuousClock.Instant?

    public static let skippedAfterFailure = "Not executed: an earlier computer action in this turn failed."
    public static let personTookOver = "Not executed: the person is using the mouse or keyboard. Check the new picture before going on."

    static let oldPicture = "Not executed: nobody was watching for the person for a while since the last picture, so things may have moved. Check the new picture before going on."

    static let passwordWasOpen = "Not executed: the person was at a password field. Check the new picture before going on."

    static let movedOn = "Something else was under the pointer by the time it got there, so nothing was clicked. Check the new picture before going on."
    static let focusChanged = "Keyboard focus or the safety check changed. Input stopped. Check the new picture before going on."

    public init(cockpit: any Cockpit, policy: SafetyPolicy, snapshot: Snapshot, patience: Duration = .seconds(240),
                refusals: Refusals = Refusals(), requester: Requester = .person, status: @escaping Status = { _ in }) {
        self.refusals = refusals; self.requester = requester
        self.cockpit = cockpit; self.policy = policy; self.snapshot = snapshot; self.patience = patience; self.status = status
    }

    /// Stops before the next action. The one already running finishes.
    public func halt(_ reason: String) { if haltReason == nil { haltReason = reason } }

    /// Someone is talking, and may be about to change the plan, so the next step waits for them to finish.
    public func hold(_ on: Bool) { heldSince = on ? (heldSince ?? .now) : nil }
    /// A radio must not keep Claude waiting for ever.
    static let longestHold = Duration.seconds(12)

    private func waitWhileHeld() async {
        while let since = heldSince, haltReason == nil, ContinuousClock.now - since < Self.longestHold, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    public func run(_ items: AsyncStream<BatchItem>) async -> [ToolOutcome] {
        await cockpit.startWatching()  // what they did before this can't be counted
        handsOn = await cockpit.handsOnCount()
        if let mark = await cockpit.watchMark(), mark != snapshot.watch { halt(Self.oldPicture) }  // while it is off, each step is refused anyway
        for await item in items {
            switch item {
            case .typing(let id, let text): await typeAhead(id, text)
            case .call(let call): await finish(call)
            }
        }
        if haltReason != nil { await cockpit.releaseEverything() }
        return outcomes
    }

    private func personIsBusy() async -> Bool { await cockpit.handsOnCount() != handsOn }

    /// Types text that is still arriving. Anything from the first line break on waits for the full, reviewed
    /// text, because Return can send a message or run a command.
    private func typeAhead(_ id: String, _ text: String) async {
        await waitWhileHeld()
        guard haltReason == nil, !deferredTyping.contains(id) else { return }
        var chunk = text
        if let i = text.firstIndex(where: { $0.isNewline || $0 == "\t" }) {
            chunk = String(text[..<i])
            deferredTyping.insert(id)
        }
        guard !chunk.isEmpty else { return }
        if await personIsBusy() { return halt(Self.personTookOver) }
        let action = ComputerAction.type(chunk)
        let now = await cockpit.target(of: action, on: snapshot)
        let safe = !now.bundleID.isEmpty && policy.review(action, target: now) == .allow
        if let first = typingTarget[id] {
            guard first.sameApp(as: now), safe else { return halt(now.panelRefusal ?? Self.focusChanged) }
        } else {
            // The full call handles an initial permission question or refusal.
            guard safe else { deferredTyping.insert(id); return }
            status("Typing")
        }
        guard await !cockpit.keysAreHidden() else { deferredTyping.insert(id); return }
        guard haltReason == nil, await !personIsBusy() else { return halt(Self.personTookOver) }
        do {
            mark()
            try await type(chunk, id: id, target: now)
        } catch {
            // Delivery may have partially succeeded. Never replay that chunk as part of the remainder.
            halt((error as? ActionError)?.message ?? "Typing stopped. Check the new picture before going on.")
        }
    }

    /// A throw can follow a partial delivery, including for a single MCP step.
    private func type(_ text: String, id: String, target: TargetInfo) async throws {
        if typingTarget[id] == nil { typingTarget[id] = target }
        try await cockpit.type(text)
        typed[id, default: ""] += text
    }

    private func mark() { if firstActionAt == nil { firstActionAt = .now } }
    private var hasActed: Bool { firstActionAt != nil }

    /// The picture excludes our panel. Only move it for an explicit click, before review, never at the final hit test.
    private func target(of action: ComputerAction, continuing first: TargetInfo?) async throws -> (target: TargetInfo, movedPanel: Bool) {
        var t = await cockpit.target(of: action, on: snapshot)
        if let first, !first.sameApp(as: t) || t.needsAccess { throw ActionError.failed(t.panelRefusal ?? Self.focusChanged) }
        guard !action.isOnlyMoving else { return (t, false) }
        var movedPanel = false
        if case .click(_, _, let p?, _) = action, t.bundleID.lowercased() == SafetyPolicy.ownBundleID {
            let front = await cockpit.frontTarget()
            if let haltReason { throw ActionError.interrupted(haltReason) }
            if await personIsBusy() { throw ActionError.interrupted(Self.personTookOver) }
            guard !front.bundleID.isEmpty, !policy.isBlocked(bundleID: front.bundleID),
                  await !cockpit.keysAreHidden(), await cockpit.preparePanel(clearOf: p, on: snapshot),
                  await cockpit.focusedFrontTarget().sameApp(as: front), await !personIsBusy(),
                  haltReason == nil, await cockpit.movePanel(clearOf: p, on: snapshot) else {
                throw ActionError.blocked(SafetyPolicy.ownWindow)
            }
            t = await cockpit.target(of: action, on: snapshot)
            guard t.sameApp(as: front), t.needsAccess || !t.role.isEmpty,
                  await cockpit.focusedFrontTarget().sameApp(as: front), await !personIsBusy() else {
                throw ActionError.failed("Claude Skydive couldn’t verify the click target and focus after moving its panel. Nothing was clicked.")
            }
            movedPanel = true
        }
        if t.needsAccess && !policy.isBlocked(bundleID: t.bundleID) {
            try await waitForAccess(to: t)
        }
        return (t, movedPanel)
    }

    private func waitForAccess(to app: TargetInfo) async throws -> Never {
        guard !app.bundleID.isEmpty else {
            throw ActionError.failed("Claude Skydive could not identify the target app. Check the new picture and focus before continuing.")
        }
        let no = Refusal(requester: requester, app: app)
        guard !refusals.contains(no) else { throw ActionError.declined(SafetyPolicy.accessDeclined(to: app, by: requester)) }
        status("Waiting for you to allow \(app.appName)")
        await cockpit.requestAccess(to: app)
        do { try await answer(about: app) } catch {
            await cockpit.doneAsking()
            // No answer counts as a no, or a client that keeps trying would keep asking.
            switch error as? ActionError { case .declined, .blocked: refusals.add(no); default: break }
            throw error
        }
        await cockpit.doneAsking()
        try await Task.sleep(for: .milliseconds(300))  // let the question close before the next picture
        // Even within one app the window, focus or controls may have changed. Flight and MCP
        // both return a fresh picture after a failed step. A grant is never recorded as a refusal.
        if let haltReason { throw ActionError.interrupted(haltReason) }
        let name = app.appName.isEmpty ? "the requested app" : app.appName
        throw ActionError.failed("macOS allowed \(name). This step and the rest of the batch were skipped. Check the new picture and focus before continuing.")
    }

    private func answer(about app: TargetInfo) async throws {
        let start = ContinuousClock.now
        while true {
            switch await cockpit.access(to: app) {
            case .allowed: return
            case .declined: throw ActionError.declined(SafetyPolicy.accessDeclined(to: app, by: requester))
            case .waiting: break
            }
            if let haltReason { throw ActionError.interrupted(haltReason) }
            guard ContinuousClock.now - start < patience else { throw ActionError.blocked(SafetyPolicy.noAccess(to: app)) }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Claude only acts while pressing Escape twice would stop it.
    private func waitUntilStoppable() async throws {
        guard await cockpit.keysAreHidden() else { return }
        status("Waiting while a password field has focus")
        let start = ContinuousClock.now
        while await cockpit.keysAreHidden() {
            if let haltReason { throw ActionError.interrupted(haltReason) }
            guard ContinuousClock.now - start < patience else { throw ActionError.blocked(SafetyPolicy.keysHidden) }
            try await Task.sleep(for: .milliseconds(150))
        }
        // They have typed or clicked something since the last picture.
        throw ActionError.interrupted(Self.passwordWasOpen)
    }

    /// Claude asks for a fixed time because it can't see the screen while it waits. After a step in the same reply,
    /// the wait ends once the screen has changed and come to rest. A wait by itself is for something slower, and runs in full.
    private func pause(_ seconds: Double) async throws -> String {
        let start = ContinuousClock.now, end = start + .seconds(seconds), mayEndEarly = hasActed
        while ContinuousClock.now < end {
            if let haltReason { throw ActionError.interrupted(haltReason) }
            if mayEndEarly, await cockpit.hasArrived(since: start) {
                return String(format: "OK, the screen changed and came to rest after %.1f seconds.", (ContinuousClock.now - start).seconds)
            }
            try await Task.sleep(for: min(.milliseconds(50), max(.zero, end - ContinuousClock.now)))
        }
        return "OK"
    }

    private func typingNotice(_ id: String, full: String? = nil) -> String {
        let progress: String
        if let sent = typed[id] {
            progress = sent == full ? "All the text was already typed." : "Some text was already typed."
        } else {
            progress = "Some text may already have been typed."
        }
        return progress + " Do not repeat it without checking the new picture."
    }

    /// An unfinished block has no tool result. A failed read discards even completed results.
    func unreportedTyping(discardingResults: Bool) -> String? {
        guard !typingTarget.isEmpty else { return nil }
        let reported = discardingResults ? [] : Set(outcomes.map { $0.call.id })
        let missing = typingTarget.keys.filter { !reported.contains($0) }
        // Prefer a confirmed delivery if another attempt ended with an error.
        guard let id = missing.first(where: { typed[$0] != nil }) ?? missing.first else { return nil }
        return typingNotice(id)
    }

    private func failure(_ call: ToolCall, _ reason: String) -> ToolOutcome {
        let takeover = reason == Self.personTookOver
        var message = reason
        // The first attempt can fail mid-chunk. Only warn on the affected call, never echo its text.
        if call.name == "type", typingTarget[call.id] != nil {
            if takeover { message = "Typing stopped because the person is using the mouse or keyboard." }
            message += " " + typingNotice(call.id, full: call.input?["text"]?.string)
        }
        return ToolOutcome(call: call, text: message, isError: true, image: nil, personTookOver: takeover)
    }

    private func failure(_ call: ToolCall, _ reason: String, because e: ActionError?) -> ToolOutcome {
        var o = failure(call, reason)
        if case .declined = e { o.declined = true }
        if case .blocked = e { o.refused = true }
        return o
    }

    private func finish(_ call: ToolCall) async {
        await waitWhileHeld()
        if let haltReason {
            outcomes.append(failure(call, haltReason))
            return
        }
        let began = ContinuousClock.now
        do {
            let (text, image) = try await execute(call)
            log.notice("step \(call.name, privacy: .public) took \((ContinuousClock.now - began).seconds, format: .fixed(precision: 2)) s")
            outcomes.append(ToolOutcome(call: call, text: text, isError: false, image: image))
        } catch {
            log.notice("step failed after \((ContinuousClock.now - began).seconds, format: .fixed(precision: 2)) s")
            let e = error as? ActionError
            let message = e?.message ?? (error is CancellationError ? "Stopped." : error.localizedDescription)
            outcomes.append(failure(call, message, because: e))
            if haltReason == nil {
                if case .interrupted = e { haltReason = Self.personTookOver } else { haltReason = Self.skippedAfterFailure }
            }
            await cockpit.releaseEverything()
        }
    }

    private func execute(_ call: ToolCall) async throws -> (String, Data?) {
        guard let input = call.input else {
            throw ActionError.invalid("The arguments were not valid JSON. Send this call again.")
        }
        if call.toolset == nil { return try await executeOwnTool(call.name, input) }

        let action = try ComputerAction.parse(name: call.name, input: input)
        for p in action.points where !snapshot.mapper.isInside(p) {
            throw ActionError.invalid("(\(Int(p.x)), \(Int(p.y))) is outside the picture, which is "
                + "\(Int(snapshot.mapper.image.width))x\(Int(snapshot.mapper.image.height)).")
        }
        if action.isPassive {
            status(action.status)
            switch action {
            case .screenshot: return ("OK", nil)  // the engine attaches a fresh picture to every batch
            case .zoom(let x0, let y0, let x1, let y1):
                return ("OK", try await cockpit.zoom(Rect(x0, y0, x1 - x0, y1 - y0), on: snapshot))
            case .wait(let seconds):
                return (try await pause(seconds), nil)
            default: return (try await cockpit.perform(action, on: snapshot), nil)
            }
        }
        if await personIsBusy() { throw ActionError.interrupted(Self.personTookOver) }

        let (seen, movedPanel) = try await target(of: action, continuing: typingTarget[call.id])
        let review = policy.review(action, target: seen)
        switch review {
        case .allow: break
        case .block(let why): throw ActionError.blocked(why)
        case .ask(let question): try await ask(question)
        }
        try await waitUntilStoppable()
        if let haltReason { throw ActionError.interrupted(haltReason) }

        status(action.status)
        mark()
        if let place = action.pressesAt {
            // A window can come in front while the pointer travels or the person answers, so look again right before pressing.
            if let p = place.first { try await cockpit.aim(at: p, on: snapshot) }
            if movedPanel, await !cockpit.focusedFrontTarget().sameApp(as: seen) {
                throw ActionError.failed("Keyboard focus changed after moving the Claude Skydive panel. Nothing was clicked.")
            }
            let now = await cockpit.target(of: action, on: snapshot), fresh = policy.review(action, target: now)
            guard now.bundleID == seen.bundleID, now.processID == seen.processID, fresh == review,
                  now.dragDestination == seen.dragDestination,
                  (review == .allow && !movedPanel) || now == seen else { throw ActionError.failed(Self.movedOn) }
        }
        switch action {
        case .key, .hold, .type:
            // Approval can take minutes. Do not prompt for, or send anything to, a replacement app.
            let now = await cockpit.target(of: action, on: snapshot)
            guard now.sameApp(as: seen), policy.review(action, target: now) == review,
                  now.isSecure == seen.isSecure, review == .allow || now == seen else { throw ActionError.failed(now.panelRefusal ?? Self.focusChanged) }
        default: break
        }
        if await personIsBusy() { throw ActionError.interrupted(Self.personTookOver) }
        if let haltReason { throw ActionError.interrupted(haltReason) }
        if case .type(let full) = action {
            // Only the part that was not typed while streaming.
            let already = typed[call.id] ?? ""
            let rest = full.hasPrefix(already) ? String(full.dropFirst(already.count)) : ""
            if !rest.isEmpty { try await type(rest, id: call.id, target: seen) }
            return ("OK", nil)
        }
        return (try await cockpit.perform(action, on: snapshot), nil)
    }

    private func ask(_ question: String) async throws {
        status("Waiting for you")
        let approved = await cockpit.approve(ApprovalRequest(question: question))
        // Answering uses the mouse or keyboard, which is not the person taking over.
        handsOn = await cockpit.handsOnCount()
        guard approved else { throw ActionError.declined("The person said no to this. Do not retry it; ask what they want instead.") }
    }

    private func executeOwnTool(_ name: String, _ input: JSONValue) async throws -> (String, Data?) {
        switch name {
        case "draw":
            let drawing = try Drawing.parse(input)
            status("Drawing")
            mark()
            await cockpit.draw(drawing, on: snapshot)
            return ("Drawn. The person sees it; your pictures do not include it.", nil)
        case "open":
            guard let what = input["target"]?.string, !what.isEmpty else { throw ActionError.invalid("open needs \"target\".") }
            guard !policy.showOnly else { throw ActionError.blocked(SafetyPolicy.showOnlyText) }
            if await personIsBusy() { throw ActionError.interrupted(Self.personTookOver) }
            try await waitUntilStoppable()
            status("Opening \(what.prefix(40))")
            mark()
            return (try await cockpit.open(what), nil)
        case "read_controls":
            status("Reading the window")
            let front = await cockpit.frontTarget()
            guard !policy.isBlocked(bundleID: front.bundleID) else { throw ActionError.blocked("The front app is on the blocked list.") }
            if front.needsAccess { try await waitForAccess(to: front) }
            return (await cockpit.outline(on: snapshot), nil)
        case "switch_display":
            guard let i = input["display"]?.integer else { throw ActionError.invalid("switch_display needs \"display\".") }
            try await cockpit.switchDisplay(to: i)
            return ("OK. Use only coordinates from the new picture.", nil)
        case "ask_person":
            guard let q = input["question"]?.string, !q.isEmpty else { throw ActionError.invalid("ask_person needs \"question\".") }
            try await ask(q)
            return ("The person said yes.", nil)
        default: throw ActionError.invalid("There is no tool called \"\(name)\".")
        }
    }
}
