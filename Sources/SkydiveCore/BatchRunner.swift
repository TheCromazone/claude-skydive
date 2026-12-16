import Foundation

public enum BatchItem: Sendable {
    case typing(id: String, String)
    case call(ToolCall)
}

public struct ToolOutcome: Sendable, Equatable {
    public var call: ToolCall
    public var text: String
    public var isError: Bool
    public var image: Data?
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
    private var handsOn = 0
    private var haltReason: String?
    private var typed: [String: String] = [:]
    private var typingAllowed: [String: Bool] = [:]
    public private(set) var outcomes: [ToolOutcome] = []
    public private(set) var firstActionAt: ContinuousClock.Instant?

    public static let skippedAfterFailure = "Not executed: an earlier computer action in this turn failed."
    public static let personTookOver = "Not executed: the person is using the mouse or keyboard. Check the new picture before going on."

    static let passwordWasOpen = "Not executed: the person was at a password field. Check the new picture before going on."

    public init(cockpit: any Cockpit, policy: SafetyPolicy, snapshot: Snapshot, patience: Duration = .seconds(60),
                status: @escaping Status = { _ in }) {
        self.cockpit = cockpit; self.policy = policy; self.snapshot = snapshot; self.patience = patience; self.status = status
    }

    /// Stops before the next action. The one already running finishes.
    public func halt(_ reason: String) { if haltReason == nil { haltReason = reason } }

    public func run(_ items: AsyncStream<BatchItem>) async -> [ToolOutcome] {
        handsOn = await cockpit.handsOnCount()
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
        guard haltReason == nil else { return }
        if typingAllowed[id] == nil {
            let review = await reviewed(.type(""))
            typingAllowed[id] = review == .allow
            if review == .allow { status("Typing") }
        }
        guard typingAllowed[id] == true, await !personIsBusy(), await !cockpit.keysAreHidden() else { typingAllowed[id] = false; return }
        var chunk = text
        if let i = text.firstIndex(where: { $0.isNewline || $0 == "\t" }) {
            chunk = String(text[..<i])
            typingAllowed[id] = false
        }
        guard !chunk.isEmpty else { return }
        do {
            mark()
            try await cockpit.type(chunk)
            typed[id, default: ""] += chunk
        } catch { typingAllowed[id] = false }
    }

    private func mark() { if firstActionAt == nil { firstActionAt = .now } }

    private func reviewed(_ action: ComputerAction) async -> Review {
        policy.review(action, target: await cockpit.target(of: action, on: snapshot))
    }

    /// Where macOS asks about each app, waits for the person's answer, then looks again at what is there.
    private func target(of action: ComputerAction) async throws -> TargetInfo {
        var t = await cockpit.target(of: action, on: snapshot)
        guard !action.isOnlyMoving else { return t }
        for _ in 0..<2 where t.needsAccess && !policy.isBlocked(bundleID: t.bundleID) {  // a drag can cross two apps
            try await waitForAccess(to: t)
            t = await cockpit.target(of: action, on: snapshot)
        }
        return t
    }

    private func waitForAccess(to app: TargetInfo) async throws {
        guard !app.bundleID.isEmpty else { throw ActionError.blocked(SafetyPolicy.noAccess(to: app)) }
        status("Waiting for you to allow \(app.appName)")
        await cockpit.requestAccess(to: app)
        let start = ContinuousClock.now
        while await !cockpit.hasAccess(to: app) {
            if let haltReason { throw ActionError.interrupted(haltReason) }
            guard ContinuousClock.now - start < patience else { throw ActionError.blocked(SafetyPolicy.noAccess(to: app)) }
            try await Task.sleep(for: .milliseconds(150))
        }
        try await Task.sleep(for: .milliseconds(300))  // the question closes and the app gets the keyboard back
        handsOn = await cockpit.handsOnCount()  // answering it is not the person taking over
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

    private func pause(_ seconds: Double) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if let haltReason { throw ActionError.interrupted(haltReason) }
            try await Task.sleep(for: min(.milliseconds(100), end - ContinuousClock.now))
        }
    }

    private func finish(_ call: ToolCall) async {
        if let haltReason {
            outcomes.append(ToolOutcome(call: call, text: haltReason, isError: true, image: nil))
            return
        }
        do {
            let (text, image) = try await execute(call)
            outcomes.append(ToolOutcome(call: call, text: text, isError: false, image: image))
        } catch {
            let e = error as? ActionError
            let message = e?.message ?? (error is CancellationError ? "Stopped." : error.localizedDescription)
            outcomes.append(ToolOutcome(call: call, text: message, isError: true, image: nil))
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
                try await pause(seconds)
                return ("OK", nil)
            default: return (try await cockpit.perform(action, on: snapshot), nil)
            }
        }
        if await personIsBusy() { throw ActionError.interrupted(Self.personTookOver) }

        switch policy.review(action, target: try await target(of: action)) {
        case .allow: break
        case .block(let why): throw ActionError.blocked(why)
        case .ask(let question): try await ask(question)
        }
        try await waitUntilStoppable()
        if let haltReason { throw ActionError.interrupted(haltReason) }

        status(action.status)
        mark()
        if case .type(let full) = action {
            // Only the part that was not typed while streaming.
            let already = typed[call.id] ?? ""
            let rest = full.hasPrefix(already) ? String(full.dropFirst(already.count)) : ""
            if !rest.isEmpty { try await cockpit.type(rest) }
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
            if await personIsBusy() { throw ActionError.interrupted(Self.personTookOver) }
            try await waitUntilStoppable()
            status("Opening \(what.prefix(40))")
            mark()
            return (try await cockpit.open(what), nil)
        case "read_controls":
            status("Reading the window")
            let front = await cockpit.frontTarget()
            if front.needsAccess, !policy.isBlocked(bundleID: front.bundleID) { try await waitForAccess(to: front) }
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
