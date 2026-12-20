import AppKit
import AVFoundation
import Observation
import os
import SkydiveCore
import SkydiveMac

private let log = Logger(subsystem: "dev.claudeskydive.app", category: "app")

/// The app's state, and the one place that connects the panel, Claude, the Mac and the microphone.
@MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, working, done, problem }
    struct Question: Equatable {
        var text: String
        var yes = "Yes, do it"
        var no = "No"
        var canAnswerInWords = true
    }
    /// macOS is asking the person about one app, and Claude is waiting for the answer.
    struct Access: Equatable {
        var app: String
        var stage: AccessQuestion.Stage
    }

    private(set) var phase = Phase.idle
    private(set) var status = ""
    private(set) var request = ""
    private(set) var reply = ""
    private(set) var hearing = ""
    private(set) var level: Float = 0
    private(set) var micOn = false
    private(set) var micReady = false
    /// A spoken conversation: Claude listens and talks at the same time.
    enum Talk: Equatable { case off, starting, on }
    private(set) var talk = Talk.off
    private(set) var talkMuted = false
    private(set) var claudeTalking = false
    private(set) var claudeLevel: Float = 0
    /// False with devices that give no echo cancelling: Claude then hears nothing while it talks.
    private(set) var canTalkOver = true
    /// A few words were too unclear to act on. Shown for a moment, so the person says them again.
    private(set) var missedWords = false
    private var forgetMissed: Task<Void, Never>?
    var isTalking: Bool { talk != .off }
    private(set) var question: Question?
    private(set) var access: Access?
    /// What the person said no to. It is not asked again until they choose to.
    private(set) var refused: [Refusal] = []
    private(set) var usage = TokenUsage()
    private(set) var firstAction: Double?
    /// The connected app that is using the Mac, if any.
    private(set) var guest: String?
    private(set) var guests = 0
    private(set) var shortcutTaken = false
    enum Account { case none, key, console }
    private(set) var account = KeyStore.claude.exists() ? Account.key : .none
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
    @ObservationIgnored private let speaker = ClaudeVoice()
    /// The voices in the person's ElevenLabs account.
    private(set) var cloudVoices: [ElevenLabs.Voice] = []
    private(set) var hasVoiceKey = false
    /// Why the Mac's voice stepped in for the chosen one. Shown for a moment.
    private(set) var voiceProblem: String?
    @ObservationIgnored private var forgetProblem: Task<Void, Never>?
    @ObservationIgnored private var sample: AVAudioPlayer?
    @ObservationIgnored private var line: VoiceLine?
    @ObservationIgnored private var lineNumber = 0
    @ObservationIgnored private var chunker = SpeechChunker()
    /// "Be quiet" was said: nothing is spoken until they say something else.
    @ObservationIgnored private var hushed = false
    /// They said something that Claude has not started on yet, so what still arrives belongs to the old reply.
    @ObservationIgnored private var awaitingStart = false
    @ObservationIgnored private var pendingBreak = false
    @ObservationIgnored private var holding = false
    @ObservationIgnored private var closing = false
    @ObservationIgnored private var lastTalk = ContinuousClock.now
    @ObservationIgnored private var idle: Task<Void, Never>?
    /// What goes to Claude's engine, in order.
    @ObservationIgnored private var chain: Task<Void, Never>?
    /// A stand-in Mac and room, to rehearse a conversation without touching the real ones.
    struct Stage { var mac: any Cockpit; var sound: any SoundDevice }
    @ObservationIgnored private let stage: Stage?
    /// Everything that happens, for a rehearsal's log.
    @ObservationIgnored var trace: ((String) -> Void)?
    @ObservationIgnored private let console: ConsoleSignIn
    @ObservationIgnored private var server: LocalServer!
    @ObservationIgnored private var hotKey: HotKey!
    @ObservationIgnored private var pendingAnswer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var watch: WatchTimer!
    @ObservationIgnored private let shared = Shared()
    @ObservationIgnored private let isLive: Bool
    /// `--doctor` posts this to have the open app look at its permissions again.
    nonisolated static let readinessAsked = Notification.Name("dev.claudeskydive.app.readiness")
    @ObservationIgnored private let refusals = Refusals()
    /// Who `guest` really is.
    @ObservationIgnored private var visitor: Requester?
    @ObservationIgnored private var personSaidNo = false
    /// Their own requests that have not started yet.
    @ObservationIgnored private var requests: [(String, Manner)] = []
    @ObservationIgnored var showPanel: () -> Void = {}
    @ObservationIgnored var hidePanel: () -> Void = {}
    @ObservationIgnored var focusPanel: () -> Void = {}
    @ObservationIgnored var isPanelVisible: () -> Bool = { false }
    @ObservationIgnored var openSetup: () -> Void = {}
    /// Moves the panel off macOS's own question.
    @ObservationIgnored var keepClear: (CGRect) -> Void = { _ in }
    @ObservationIgnored var giveWay: () -> Void = {}

    /// Values read from other threads.
    private final class Shared: @unchecked Sendable {
        private let lock = NSLock()
        private var _policy = SafetyPolicy(), _busy = false
        var policy: SafetyPolicy { get { lock.withLock { _policy } } set { lock.withLock { _policy = newValue } } }
        var busy: Bool { get { lock.withLock { _busy } } set { lock.withLock { _busy = newValue } } }
    }

    /// `live` is off when drawing the interface for tests, so nothing is listened to or registered.
    init(live: Bool = true, prefs: Prefs = .load(), client: (any ModelClient)? = nil, stage: Stage? = nil) {
        self.prefs = prefs
        self.stage = stage
        isLive = live
        engine = Engine(overlay: overlay)
        let console = ConsoleSignIn()
        self.console = console
        shared.policy = prefs.policy
        flight = Flight(client: client ?? AnthropicClient { again in
            if let t = await console.token(fresh: again) { return .token(t) }
            return KeyStore.claude.load().map(Credential.key)
        }, cockpit: stage?.mac ?? engine, config: prefs.flight, refusals: refusals) { [weak self] e in
            Task { @MainActor in self?.handle(e) }
        }
        ears = Ears { [weak self] e in Task { @MainActor in self?.handle(e) } }
        speaker.onProblem = { [weak self] p in Task { @MainActor in self?.note(voiceProblem: p.message) } }
        hasVoiceKey = live && KeyStore.elevenLabs.exists()
        cloudVoices = prefs.cloudVoice.map { [$0] } ?? []
        chooseVoice()
        engine.onApproval = { [weak self] r in await self?.ask(Question(text: r.question)) ?? false }
        engine.onAccess = { [weak self] app, stage in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.accessChanged(app.appName, stage) } }  // in order
        }
        engine.hands.onDoubleEscape = { [weak self] in Task { @MainActor in self?.stop() } }
        voice.onSpeaking = { [weak self] on in self?.ears.mute(on) }
        watch = WatchTimer(.init(guest: { [weak self] in self?.guest == nil ? nil : self?.visitor }, start: { [weak self] in self?.guestStarts() },
                                 pause: { [weak self] in self?.guestPauses() }, stop: { [weak self] in await self?.stopWatching() }))
        let engine = self.engine, shared = self.shared, options = prefs.engine
        let refusals = self.refusals
        refusals.onChange = { [weak self] all in DispatchQueue.main.async { MainActor.assumeIsolated { self?.refused = all } } }
        server = LocalServer { [weak self] id in
            MCPSession(id: id, cockpit: engine, policy: { shared.policy }, refusals: refusals, hooks: .init(
                authorize: { [weak self] client in await self?.welcome(client) ?? .busy },
                status: { [weak self] s in Task { @MainActor in self?.guestStatus(s) } },
                begin: { [weak self] client in await self?.watch.begin(client) ?? false },
                end: { [weak self] in await self?.watch.end() },
                mayLetGo: { [weak self] client in await self?.mayLetGo(client) ?? true },
                isTaken: { shared.busy }))
        }
        server.onClientCount = { [weak self] n in Task { @MainActor in self?.guestsChanged(n) } }
        Task { await engine.update(options) }
        guard live else { return }
        refreshAccount()
        hotKey = HotKey { [weak self] in self?.toggle() }
        shortcutTaken = !hotKey.set(prefs.shortcut)
        if prefs.allowsMCP { startServer() }
        DistributedNotificationCenter.default().addObserver(forName: Self.readinessAsked, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteReadiness() }
        }
        noteReadiness()
    }

    /// Writes down whether the app can work, for `--doctor` and for anyone setting it up. Facts only, never a key or a word of the person's.
    func noteReadiness() {
        guard isLive else { return }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let r = Readiness(app: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                          macOS: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
                          accessibility: Permission.accessibility.isGranted, screenRecording: Permission.screen.isGranted,
                          inputMonitoring: Permission.input.isGranted,
                          account: account == .console ? .console : account == .key ? .key : .none,
                          connections: prefs.allowsMCP, showMode: prefs.showOnly, stableSignature: Signature.isStable)
        do { try r.write(to: Readiness.url(in: LocalServer.folder)) } catch { log.error("readiness not written") }
    }

    private func prefsChanged(from old: Prefs) {
        prefs.save()
        noteReadiness()
        shared.policy = prefs.policy
        let engine = self.engine, flight = self.flight!, options = prefs.engine, config = prefs.flight
        Task { await engine.update(options); await flight.update(config) }
        if prefs.shortcut != old.shortcut, let hotKey { shortcutTaken = !hotKey.set(prefs.shortcut) }
        if prefs.allowsMCP != old.allowsMCP { prefs.allowsMCP ? startServer() : server.stop() }
        chooseVoice()
    }

    private func startServer() {
        do { try server.start() } catch { show(problem: (error as? ActionError)?.message ?? error.localizedDescription) }
    }

    func shutDown() {
        server.stop()
        ears.stop()
        endTalk()
        overlay.clear(animated: false)
    }

    // MARK: Account

    func refreshAccount() {
        account = KeyStore.claude.exists() ? .key : .none
        let console = self.console
        Task { if await console.token() != nil { account = .console }; noteReadiness() }
    }

    /// Returns what went wrong, if anything did.
    func signIn() async -> ConsoleSignIn.Problem? {
        guard !isSigningIn else { return nil }
        isSigningIn = true
        defer { isSigningIn = false }
        do { try await console.signIn() } catch { return error as? ConsoleSignIn.Problem ?? .notFinished }
        account = .console
        noteReadiness()
        NSApp.activate()
        return nil
    }

    func cancelSignIn() { let console = self.console; Task { await console.cancel() } }

    func signOut() async -> Bool {
        guard await console.signOut() else { return false }
        account = KeyStore.claude.exists() ? .key : .none
        noteReadiness()
        return true
    }

    // MARK: Asking Claude

    var isWorking: Bool { phase == .working }
    var isReady: Bool { hasAccount && Permission.allCases.allSatisfy(\.isGranted) }

    func toggle() {
        if isPanelVisible(), !isWorking { return close() }
        openAndFocus()
        guard hasAccount, !micOn, !isTalking else { return }
        if prefs.talksOnOpen { toggleTalk() } else if prefs.listensOnOpen { toggleMic() }
    }

    func openAndFocus() {
        showPanel()
        focusPanel()
        focusRequests += 1
        wake()
    }

    func close() {
        if micOn { toggleMic() }
        endTalk()
        voice.hush()
        hidePanel()
        watch.stop(after: .zero)
    }

    func send(_ text: String, _ how: Manner = .typed) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let q = question {
            if q.canAnswerInWords, let yes = SafetyPolicy.answer(text) { return answer(yes) }
            answer(false)  // anything else is a change of plan
            if guest != nil { return }
        }
        if stage == nil {
            // "Scroll down" and the like need no model, so they work before Claude is connected.
            guard hasAccount || (prefs.instantCommands && InstantCommand.mayBeOne(text)) else { return show(problem: "Connect Claude in Settings to start.") }
            guard Permission.screen.isGranted, Permission.accessibility.isGranted else {
                noteReadiness()
                openSetup()
                return show(problem: "Claude Skydive needs two permissions before it can fly.")
            }
        }
        voice.hush()
        quiet()
        (hushed, awaitingStart) = (false, isTalking)
        refusals.drop { $0 == .person }  // a new request of their own is a fresh start
        if !isWorking { overlay.clear(animated: true) }
        begin()
        shared.busy = true
        engine.hands.forgive()
        handOver(text, how)
    }

    /// One at a time: what a connected app was doing ends, and it lets go, before their own request starts.
    private func handOver(_ text: String, _ how: Manner) {
        let hadGuest = guest != nil
        guest = nil
        requests.append((text, how))
        inOrder { [self] in
            if hadGuest { await server.haltAll() }
            await watch.untilFree()
            if hadGuest { await engine.releaseEverything() }
            while !requests.isEmpty { let (text, how) = requests.removeFirst(); await flight.submit(text, how) }  // none are left after Stop
            if requests.isEmpty, awaitingStart { awaitingStart = false }  // it was stopped before it began
        }
    }

    /// Runs after everything queued before it: a hold must not overtake the message it was waiting for.
    private func inOrder(_ work: @escaping @MainActor () async -> Void) {
        let before = chain
        chain = Task { await before?.value; await work() }
    }

    /// While someone is talking to it, Claude starts no new step.
    private func hold(_ on: Bool) {
        guard holding != on else { return }
        holding = on
        let flight = self.flight!
        inOrder { await flight.hold(on) }
    }

    private func begin() {
        if stage == nil {
            watch.keepOn()
            giveWay()  // our own windows must not be what Claude types into
            engine.hands.start()
            overlay.setGlow(true)
        }
        phase = .working
        reply = ""
        status = "Looking"
        tellLine()  // from now on "okay" is a nod
    }

    func stop() {
        answer(false)
        voice.hush()
        quiet()
        let flight = self.flight!, server = self.server!
        Task { await flight.stop(); await server.haltAll() }
        if guest != nil {
            if let visitor { refusals.add(Refusal(requester: visitor)) }  // or its next try would ask again at once
            guest = nil
            finish(.done, "Stopped.")
        }
        if !requests.isEmpty { requests = []; finish(.done, "Stopped.") }
    }

    func newConversation() {
        stop()
        let flight = self.flight!
        Task { await flight.reset() }
        (request, reply, status, usage, phase) = ("", "", "", TokenUsage(), .idle)
        overlay.clear(animated: true)
    }

    private func handle(_ e: FlightEvent) {
        trace?("claude: \(e)")
        switch e {
        case .started(let t):
            request = t
            begin()
            (awaitingStart, pendingBreak, chunker) = (false, false, SpeechChunker())
            line?.tell(.newAnswer)
        case .status(let s): if isWorking { status = s }
        case .newLine:
            (reply, pendingBreak) = ("", false)
            sayRest()
            line?.tell(.newNote)
        case .say(let t):
            // A break shows only if more follows, so the panel never ends on an empty line.
            if t == "\n" { pendingBreak = !reply.isEmpty } else { reply += (pendingBreak ? "\n" : "") + t; pendingBreak = false }
            if !awaitingStart, !hushed { chunker.add(t).forEach(say) }
        case .usage(let u): usage = u
        case .firstAction(let s): firstAction = s
        case .finished(let words):
            // Said already if Claude wrote it. If the app wrote it, such as "Done.", it is said now.
            let isNew = !reply.contains(words.prefix(40))
            sayRest()
            finish(.done, SpokenText.clean(words).isEmpty && isTalking ? "" : words)
            if isTalking { if isNew, !hushed { say(SpokenText.clean(words)) } } else if prefs.speaksReplies { voice.say(words) }
        case .stopped: finish(.done, "Stopped.")
        case .failed(let m): finish(.problem, m); if !hushed { say(m) }
        }
    }

    private func finish(_ p: Phase, _ words: String) {
        shared.busy = false
        phase = p
        reply = words
        status = ""
        if stage == nil {
            overlay.setGlow(false)
            engine.hands.stop()
            watch.stop(after: .seconds(20))
        }
        tellLine()
    }

    private func show(problem: String) {
        if isWorking { reply = problem } else { (phase, reply, status) = (.problem, problem, "") }
        say(problem)
    }

    /// Watching the screen costs power and shows the system's recording light, so it runs only around use.
    private func wake() {
        guard stage == nil else { return }
        let engine = self.engine, console = self.console
        Task { await engine.warmUp() }
        Task { _ = await console.token() }  // ready before the first request needs it
        noteReadiness()
        if !isWorking { watch.stop(after: .seconds(60)) }
    }

    private func stopWatching() async {
        guard !shared.busy else { return }
        if isWorking { (phase, status) = (.idle, "") }  // a connected app that has had nothing to do for a while
        engine.hands.stop()
        await engine.coolDown()
    }

    // MARK: Questions

    private func ask(_ q: Question) async -> Bool {
        pendingAnswer?.resume(returning: false)
        pendingAnswer = nil
        personSaidNo = false
        question = q
        callForAttention()
        tellLine()
        if q.canAnswerInWords { say(q.text) }  // even after "be quiet": Claude can't go on without an answer
        return await withCheckedContinuation { pendingAnswer = $0 }
    }

    func answer(_ yes: Bool, byPerson: Bool = true) {
        if question != nil { personSaidNo = byPerson && !yes }
        question = nil
        let c = pendingAnswer
        pendingAnswer = nil
        c?.resume(returning: yes)
        engine.hands.forgive()
        tellLine()
    }

    /// For a stand-in Mac, which has no engine to ask through.
    func approval(_ r: ApprovalRequest) async -> Bool { await ask(Question(text: r.question)) }

    /// For the buttons. Only a real click counts: nothing Claude sends to the Mac can approve itself.
    func clicked(_ yes: Bool) {
        if yes, NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData) == Pilot.tag { return }
        answer(yes)
    }

    private func callForAttention() {
        showPanel()
        if !isTalking { NSSound(named: "Glass")?.play() }  // in a conversation the question is asked aloud
        NSApp.requestUserAttention(.criticalRequest)  // the Dock icon bounces until the person comes
    }

    private func accessChanged(_ app: String, _ stage: AccessQuestion.Stage?) {
        guard let stage else { access = nil; return }
        let isNew = access == nil
        access = Access(app: app.isEmpty ? "this app" : app, stage: stage)
        if isNew || stage == .missing { callForAttention() }
        if case .shown(let frame) = stage { keepClear(frame) }
    }

    func showMacOSQuestion() { AccessQuestion.bringForward() }
    func askMacOSAgain() { engine.askAgain() }
    func refuseAccess() { engine.refuseAccess() }

    /// Asks nothing by itself: the next time it is needed, the question comes back.
    func letAskAgain(_ r: Refusal) {
        guard NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData) != Pilot.tag else { return }
        refusals.lift(r)
    }
    func openAccessibilitySettings() { NSWorkspace.shared.open(Permission.accessibility.settingsURL) }

    // MARK: Connected apps

    private func welcome(_ client: Requester) async -> MCPSession.Welcome {
        let q = Question(text: "Let “\(client.name)” see and use this Mac until it disconnects?", yes: "Allow", no: "Don’t allow", canAnswerInWords: false)
        guard let ok = await watch.admit(unless: { isWorking }, ask: { await ask(q) }, take: {
            (guest, visitor, request) = (client.name, client, client.name)
            begin()
            watch.stop(after: WatchTimer.patience)  // in case it is gone and never calls
        }) else { return .busy }
        guard ok else { return personSaidNo ? .refused : .busy }
        await engine.releaseEverything()  // what the one before still held
        return .allowed
    }

    /// Only for what it held itself.
    private func mayLetGo(_ client: Requester) -> Bool { guest == nil ? !shared.busy : visitor == client }

    private func guestStarts() {
        if question?.canAnswerInWords == false { answer(false, byPerson: false) }  // one who wants in has to try again later
        engine.hands.start()
        overlay.setGlow(true)
        (phase, status) = (.working, "Looking")
    }

    private func guestPauses() {
        overlay.setGlow(false)
        status = "Waiting for \(guest ?? "")"
    }

    /// Words only. They arrive a little late, sometimes after the call or after Stop.
    private func guestStatus(_ s: String) {
        if guest != nil, watch.isInUse { status = s }
    }

    private func guestsChanged(_ n: Int) {
        guests = n
        refusals.drop { $0 != .person && !Peer.isRunning($0.id) }
        guard n == 0 else { return }
        if question?.canAnswerInWords == false { answer(false, byPerson: false) }
        if guest != nil { let name = guest!; guest = nil; finish(.done, "\(name) disconnected.") }
    }

    // MARK: Voice

    func toggleMic() {
        if !micOn { endTalk() }  // one microphone, one way of listening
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

    // MARK: Voice mode

    func toggleTalk() {
        if isTalking { return endTalk() }
        guard hasAccount || stage != nil else { return show(problem: "Connect Claude in Settings to start.") }
        if micOn { toggleMic() }
        voice.hush()
        (talk, talkMuted, hearing, hushed, awaitingStart, closing, canTalkOver, missedWords) = (.starting, false, "", false, false, false, true, false)
        if !isWorking { reply = "" }
        lineNumber += 1
        let n = lineNumber
        let line = VoiceLine(device: stage?.sound ?? LiveSound(), reader: AppleReader(), maker: speaker) { [weak self] e in
            Task { @MainActor in if self?.lineNumber == n { self?.handle(e) } }
        }
        self.line = line
        tellLine()
        Task { await line.start() }
        wake()
    }

    func endTalk() {
        guard isTalking else { return }
        let line = self.line
        lineNumber += 1
        (self.line, talk, talkMuted, hearing, level, claudeTalking, claudeLevel, closing) = (nil, .off, false, "", 0, false, 0, false)
        idle?.cancel()
        hold(false)
        Task { await line?.stop() }
    }

    func toggleTalkMute() {
        guard isTalking else { return }
        talkMuted.toggle()
        if talkMuted { hearing = ""; hold(false) }
        line?.tell(.mute(talkMuted))
    }

    private func chooseVoice() {
        speaker.mac.choose(voice: prefs.voiceID, pace: prefs.voicePace.rate)
        guard isLive, prefs.voiceFrom == .elevenLabs, hasVoiceKey, let v = prefs.cloudVoice, let key = KeyStore.elevenLabs.load() else { return speaker.choose(nil) }
        speaker.choose(.init(key: key, voice: v.id, pace: prefs.voicePace.cloud))
    }

    /// Returns what is wrong with the key, or nil once it is saved.
    func addVoiceKey(_ key: String) async -> String? {
        do { cloudVoices = try await ElevenLabs(key: key).voices() }
        catch { return (error as? ElevenLabs.Problem)?.message ?? "Couldn’t check the key." }
        guard let first = cloudVoices.first else { return "This ElevenLabs account has no voices yet. Add one there first." }
        guard KeyStore.elevenLabs.save(key) else { return "Couldn’t save the key in your keychain." }
        hasVoiceKey = true
        if !cloudVoices.contains(where: { $0 == prefs.cloudVoice }) { prefs.cloudVoice = first }
        chooseVoice()
        return nil
    }

    func removeVoiceKey() {
        KeyStore.elevenLabs.remove()
        (hasVoiceKey, cloudVoices, prefs.cloudVoice) = (false, [], nil)
        chooseVoice()
    }

    func loadVoices() async {
        guard isLive, let key = KeyStore.elevenLabs.load() else { return }
        do {
            let all = try await ElevenLabs(key: key).voices()
            guard hasVoiceKey, !all.isEmpty else { return }
            cloudVoices = all
            prefs.cloudVoice = all.first { $0.id == prefs.cloudVoice?.id } ?? all.first  // it may have a new name
        } catch { note(voiceProblem: (error as? ElevenLabs.Problem)?.message ?? "Couldn’t load the voices.") }
    }

    private func note(voiceProblem p: String) {
        voiceProblem = p
        forgetProblem?.cancel()
        forgetProblem = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.voiceProblem = nil }
        }
    }

    /// Plays a sentence in the chosen voice, for the settings window.
    func tryVoice() {
        let speaker = self.speaker
        speaker.choose(nil)  // whatever went wrong before may be fixed by now
        chooseVoice()
        Task {
            var sound: [Float] = []
            for await c in speaker.speak("Hi, I’m Claude. Tell me what to do, and talk over me whenever you like.", rate: VoiceLine.voiceRate) { sound += c.samples }
            sample = try? AVAudioPlayer(data: Sound.wav(sound, VoiceLine.voiceRate))
            sample?.play()
        }
    }

    private func say(_ text: String) { if talk == .on, !text.isEmpty { line?.tell(.say(text)) } }
    private func sayRest() { if let rest = chunker.finish(), !awaitingStart, !hushed { say(rest) } }
    /// Stops Claude's voice, not its work.
    private func quiet() { chunker = SpeechChunker(); line?.tell(.hush) }
    private func tellLine() { line?.tell(.expect(busy: isWorking, asked: question != nil)) }

    private func handle(_ e: VoiceLine.Event) {
        if let trace { if case .level = e {} else { trace("voice: \(e)") } }
        switch e {
        case .ready:
            talk = .on
            lastTalk = .now
            idle = Task { [weak self] in
                // An empty room with the radio on should not keep a microphone open, or run up a bill.
                while !Task.isCancelled, let self {
                    try? await Task.sleep(for: .seconds(30))
                    if !Task.isCancelled, !self.isWorking, !self.claudeTalking, ContinuousClock.now - self.lastTalk > .seconds(600) {
                        self.endTalk()
                        if self.reply.isEmpty { self.reply = "Voice mode ended after ten quiet minutes." }
                    }
                }
            }
        case .level(let mic, let claude): (level, claudeLevel) = (level * 0.7 + mic * 0.3, claudeLevel * 0.6 + claude * 0.4)
        case .hearing(let t):
            if hearing.isEmpty, !isWorking { wake() }  // the picture is ready by the time they finish
            (hearing, lastTalk, missedWords) = (t, .now, false)
            hold(true)
        case .cutIn: break
        case .canTalkOver(let can): canTalkOver = can
        case .talking(let on):
            (claudeTalking, lastTalk) = (on, .now)
            if !on, closing { endTalk() }
        case .nothing: hearing = ""; hold(false)
        case .missed:
            missedWords = true
            forgetMissed?.cancel()
            forgetMissed = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { self?.missedWords = false }
            }
        case .heard(let h): (hearing, missedWords) = ("", false); heard(h)
        case .failed(let m):
            endTalk()
            if isWorking { reply = m } else { (phase, reply, status) = (.problem, m, "") }
        }
    }

    private func heard(_ h: VoiceLine.Heard) {
        lastTalk = .now
        // The few words that must work at once, whatever else is going on.
        switch h.remark {
        case .stop, .wait:
            hold(false)
            guard isWorking || question != nil else { return quiet() }
            stop()
            return say(h.remark == .stop ? "Okay, stopped." : "Okay, I’ll wait.")
        case .quiet: hushed = true; hold(false); return quiet()
        case .goodbye:
            hold(false)
            quiet()
            say("Bye for now.")
            let n = lineNumber
            Task {
                try? await Task.sleep(for: .milliseconds(400))  // by now it is being said
                guard lineNumber == n else { return }
                closing = true
                if !claudeTalking { return endTalk() }
                try? await Task.sleep(for: .seconds(4))
                if lineNumber == n { endTalk() }
            }
            return
        case .nod, .nothing: return hold(false)
        case .request: break
        }
        if let q = question, q.canAnswerInWords {
            switch SafetyPolicy.spokenAnswer(h.text) {
            case true?:
                hold(false)
                // Nothing that comes out of a loudspeaker may give permission: not Claude's own voice, and not a video.
                if h.mayBeEcho { return say("Say it once more.") }
                if stage == nil, OtherSound.isPlaying() { return say("I can’t take a spoken yes while other sound is playing. Click the button instead.") }
                return answer(true)
            case false?: hold(false); return answer(false)
            case nil: if SafetyPolicy.answer(h.text) == true || Remark.isYesHum(h.text) { hold(false); return say("To be sure, say “go ahead”.") }
            }
        } else if question != nil { hold(false); return say("Use the buttons for this one.") }
        send(h.text, .spoken(cutOff: h.cutOff))  // with a question open, this is a change of plan
        hold(false)
    }

    // MARK: Pictures for tests and the README

    func pose(phase: Phase, status: String = "", request: String = "", reply: String = "", question: Question? = nil, mic: Bool = false, hearing: String = "",
              guest: String? = nil, account: Account = .key, access: Access? = nil, refused: [Refusal] = [], talk: Talk = .off, muted: Bool = false, speaking: Bool = false,
              talkOver: Bool = true, missed: Bool = false) {
        (self.talk, talkMuted, claudeTalking, claudeLevel, canTalkOver, missedWords) = (talk, muted, speaking, speaking ? 0.08 : 0, talkOver, missed)
        (self.access, self.refused) = (access, refused)
        (self.phase, self.status, self.request, self.reply, self.question) = (phase, status, request, reply, question)
        (micOn, micReady, self.hearing, self.guest, self.account) = (mic, mic, hearing, guest, account)
        level = mic || (talk == .on && !hearing.isEmpty) ? 0.05 : 0
    }
}
