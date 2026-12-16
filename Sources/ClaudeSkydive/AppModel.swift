import AppKit
import Observation
import SkydiveCore
import SkydiveMac

/// The app's state, and the one place that connects the panel, Claude, the Mac and the microphone.
@MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, working, done, problem }
    struct Question: Equatable {
        var text: String
        var yes = "Yes, do it"
        var no = "No"
        var canAnswerInWords = true
    }

    private(set) var phase = Phase.idle
    private(set) var status = ""
    private(set) var request = ""
    private(set) var reply = ""
    private(set) var hearing = ""
    private(set) var level: Float = 0
    private(set) var micOn = false
    private(set) var micReady = false
    private(set) var question: Question?
    private(set) var usage = TokenUsage()
    private(set) var firstAction: Double?
    /// The connected app that is using the Mac, if any.
    private(set) var guest: String?
    private(set) var guests = 0
    private(set) var shortcutTaken = false
    enum Account { case none, key, console }
    private(set) var account = KeyStore.exists() ? Account.key : .none
    private(set) var isSigningIn = false
    var hasAccount: Bool { account != .none }
    var draft = ""
    var focusRequests = 0

    var prefs: Prefs { didSet { if prefs != oldValue { prefsChanged(from: oldValue) } } }

    @ObservationIgnored let overlay = Overlay()
    @ObservationIgnored let engine: Engine
    @ObservationIgnored private var flight: Flight!
    @ObservationIgnored private var ears: Ears!
    @ObservationIgnored private let voice = Voice()
    @ObservationIgnored private let console: ConsoleSignIn
    @ObservationIgnored private var server: LocalServer!
    @ObservationIgnored private var hotKey: HotKey!
    @ObservationIgnored private var pendingAnswer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var rest: Task<Void, Never>?
    @ObservationIgnored private let shared = Shared()
    @ObservationIgnored var showPanel: () -> Void = {}
    @ObservationIgnored var hidePanel: () -> Void = {}
    @ObservationIgnored var focusPanel: () -> Void = {}
    @ObservationIgnored var isPanelVisible: () -> Bool = { false }
    @ObservationIgnored var openSetup: () -> Void = {}

    /// Values read from other threads.
    private final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var _policy = SafetyPolicy(), _busy = false
        var policy: SafetyPolicy { get { lock.withLock { _policy } } set { lock.withLock { _policy = newValue } } }
        var busy: Bool { get { lock.withLock { _busy } } set { lock.withLock { _busy = newValue } } }
    }

    /// `live` is off when drawing the interface for tests, so nothing is listened to or registered.
    init(live: Bool = true, prefs: Prefs = .load(), client: (any ModelClient)? = nil) {
        self.prefs = prefs
        engine = Engine(overlay: overlay)
        let console = ConsoleSignIn()
        self.console = console
        shared.policy = prefs.policy
        flight = Flight(client: client ?? AnthropicClient { again in
            if let t = await console.token(fresh: again) { return .token(t) }
            return KeyStore.load().map(Credential.key)
        }, cockpit: engine, config: prefs.flight) { [weak self] e in
            Task { @MainActor in self?.handle(e) }
        }
        ears = Ears { [weak self] e in Task { @MainActor in self?.handle(e) } }
        engine.onApproval = { [weak self] r in await self?.ask(Question(text: r.question)) ?? false }
        engine.hands.onDoubleEscape = { [weak self] in Task { @MainActor in self?.stop() } }
        voice.onSpeaking = { [weak self] on in self?.ears.mute(on) }
        let engine = self.engine, shared = self.shared, options = prefs.engine
        server = LocalServer { [weak self] in
            MCPSession(cockpit: engine, policy: { shared.policy }, hooks: .init(
                authorize: { [weak self] client in await self?.welcome(client) ?? false },
                status: { [weak self] s in Task { @MainActor in self?.guestStatus(s) } },
                isTaken: { shared.busy }))
        }
        server.onClientCount = { [weak self] n in Task { @MainActor in self?.guestsChanged(n) } }
        Task { await engine.update(options) }
        guard live else { return }
        refreshAccount()
        hotKey = HotKey { [weak self] in self?.toggle() }
        shortcutTaken = !hotKey.set(prefs.shortcut)
        if prefs.allowsMCP { startServer() }
    }

    private func prefsChanged(from old: Prefs) {
        prefs.save()
        shared.policy = prefs.policy
        let engine = self.engine, flight = self.flight!, options = prefs.engine, config = prefs.flight
        Task { await engine.update(options); await flight.update(config) }
        if prefs.shortcut != old.shortcut, let hotKey { shortcutTaken = !hotKey.set(prefs.shortcut) }
        if prefs.allowsMCP != old.allowsMCP { prefs.allowsMCP ? startServer() : server.stop() }
    }

    private func startServer() {
        do { try server.start() } catch { show(problem: (error as? ActionError)?.message ?? error.localizedDescription) }
    }

    func shutDown() {
        server.stop()
        ears.stop()
        overlay.clear(animated: false)
    }

    // MARK: Account

    func refreshAccount() {
        account = KeyStore.exists() ? .key : .none
        let console = self.console
        Task { if await console.token() != nil { account = .console } }
    }

    /// Returns what went wrong, if anything did.
    func signIn() async -> ConsoleSignIn.Problem? {
        guard !isSigningIn else { return nil }
        isSigningIn = true
        defer { isSigningIn = false }
        do { try await console.signIn() } catch { return error as? ConsoleSignIn.Problem ?? .notFinished }
        account = .console
        NSApp.activate()
        return nil
    }

    func cancelSignIn() { let console = self.console; Task { await console.cancel() } }

    func signOut() async -> Bool {
        guard await console.signOut() else { return false }
        account = KeyStore.exists() ? .key : .none
        return true
    }

    // MARK: Asking Claude

    var isWorking: Bool { phase == .working }
    var isReady: Bool { hasAccount && Permission.allCases.allSatisfy(\.isGranted) }

    func toggle() {
        if isPanelVisible(), !isWorking { return close() }
        openAndFocus()
        if prefs.listensOnOpen, !micOn, hasAccount { toggleMic() }
    }

    func openAndFocus() {
        showPanel()
        focusPanel()
        focusRequests += 1
        wake()
    }

    func close() {
        if micOn { toggleMic() }
        voice.hush()
        hidePanel()
        rested(after: 0)
    }

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let q = question {
            if q.canAnswerInWords, let yes = SafetyPolicy.answer(text) { return answer(yes) }
            answer(false)  // anything else is a change of plan
            if guest != nil { return }
        }
        guard hasAccount else { return show(problem: "Connect Claude in Settings to start.") }
        guard Permission.screen.isGranted, Permission.accessibility.isGranted else {
            openSetup()
            return show(problem: "Claude Skydive needs two permissions before it can fly.")
        }
        voice.hush()
        if !isWorking { overlay.clear(animated: true) }
        begin()
        shared.busy = true
        if guest != nil { guest = nil; let s = server!; Task { await s.haltAll() } }
        engine.hands.forgive()
        let flight = self.flight!
        Task { await flight.submit(text) }
    }

    private func begin() {
        rest?.cancel()
        if NSApp.isActive { NSApp.deactivate() }  // our settings window must not be what Claude types into
        engine.hands.start()
        overlay.setGlow(true)
        phase = .working
        reply = ""
        status = "Looking"
    }

    func stop() {
        answer(false)
        voice.hush()
        let flight = self.flight!, server = self.server!
        Task { await flight.stop(); await server.haltAll() }
        if guest != nil { guest = nil; finish(.done, "Stopped.") }
    }

    func newConversation() {
        stop()
        let flight = self.flight!
        Task { await flight.reset() }
        (request, reply, status, usage, phase) = ("", "", "", TokenUsage(), .idle)
        overlay.clear(animated: true)
    }

    private func handle(_ e: FlightEvent) {
        switch e {
        case .started(let t): request = t; begin()
        case .status(let s): if isWorking { status = s }
        case .newLine: reply = ""
        case .say(let t): reply += t
        case .usage(let u): usage = u
        case .firstAction(let s): firstAction = s
        case .finished(let words): finish(.done, words); if prefs.speaksReplies { voice.say(words) }
        case .stopped: finish(.done, "Stopped.")
        case .failed(let m): finish(.problem, m)
        }
    }

    private func finish(_ p: Phase, _ words: String) {
        shared.busy = false
        phase = p
        reply = words
        status = ""
        overlay.setGlow(false)
        engine.hands.stop()
        rested(after: 20)
    }

    private func show(problem: String) { phase = .problem; reply = problem; status = "" }

    /// Watching the screen costs power and shows the system's recording light, so it runs only around use.
    private func wake() {
        rest?.cancel()
        let engine = self.engine, console = self.console
        Task { await engine.warmUp() }
        Task { _ = await console.token() }  // ready before the first request needs it
        if !isWorking { rested(after: 60) }
    }

    private func rested(after seconds: Double) {
        rest?.cancel()
        let engine = self.engine
        rest = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { await engine.coolDown() }
        }
    }

    // MARK: Questions

    private func ask(_ q: Question) async -> Bool {
        pendingAnswer?.resume(returning: false)
        pendingAnswer = nil
        showPanel()
        question = q
        NSSound(named: "Pop")?.play()
        return await withCheckedContinuation { pendingAnswer = $0 }
    }

    func answer(_ yes: Bool) {
        question = nil
        let c = pendingAnswer
        pendingAnswer = nil
        c?.resume(returning: yes)
        engine.hands.forgive()
    }

    /// For the buttons. Only a real click counts: nothing Claude sends to the Mac can approve itself.
    func clicked(_ yes: Bool) {
        if yes, NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData) == Pilot.tag { return }
        answer(yes)
    }

    // MARK: Connected apps

    private func welcome(_ client: String) async -> Bool {
        guard !isWorking else { return false }
        let ok = await ask(Question(text: "Let “\(client)” see and use this Mac until it disconnects?", yes: "Allow", no: "Don’t allow", canAnswerInWords: false))
        guard ok else { return false }
        guest = client
        request = client
        begin()
        return true
    }

    private func guestStatus(_ s: String) {
        guard guest != nil else { return }
        status = s
        guard s.hasPrefix("Waiting for"), question == nil else {
            rest?.cancel()
            phase = .working
            overlay.setGlow(true)
            return
        }
        // A connected app can stay connected all day. Stop watching the screen while it has nothing to do.
        overlay.setGlow(false)
        rest?.cancel()
        let engine = self.engine
        rest = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            (phase, status) = (.idle, "")
            engine.hands.stop()
            await engine.coolDown()
        }
    }

    private func guestsChanged(_ n: Int) {
        guests = n
        guard n == 0 else { return }
        if question?.canAnswerInWords == false { answer(false) }
        if guest != nil { let name = guest!; guest = nil; finish(.done, "\(name) disconnected.") }
    }

    // MARK: Voice

    func toggleMic() {
        micOn.toggle()
        micReady = false
        hearing = ""
        level = 0
        let ears = self.ears!
        if micOn { if !isWorking { reply = "" }; Task { await ears.start() } } else { ears.stop() }
    }

    private func handle(_ e: Ears.Event) {
        guard micOn else { return }
        switch e {
        case .ready: micReady = true
        case .level(let l): level = level * 0.7 + l * 0.3
        case .hearing(let t): hearing = t
        case .heard(let t):
            hearing = ""
            if let q = question {
                if q.canAnswerInWords, let yes = SafetyPolicy.spokenAnswer(t) { answer(yes) }
                return  // while a question is open, other talk is ignored rather than guessed at
            }
            if isWorking, ["stop", "stop it", "cancel", "never mind"].contains(t.lowercased().trimmingCharacters(in: .punctuationCharacters)) { return stop() }
            send(t)
        case .failed(let m): micOn = false; show(problem: m)
        }
    }

    // MARK: Pictures for tests and the README

    func pose(phase: Phase, status: String = "", request: String = "", reply: String = "", question: Question? = nil, mic: Bool = false, hearing: String = "",
              guest: String? = nil, account: Account = .key) {
        (self.phase, self.status, self.request, self.reply, self.question) = (phase, status, request, reply, question)
        (micOn, micReady, self.hearing, self.guest, self.account) = (mic, mic, hearing, guest, account)
        level = mic ? 0.05 : 0
    }
}
