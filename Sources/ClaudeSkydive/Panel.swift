import AppKit
import SkydiveCore
import SkydiveMac
import SwiftUI

/// The floating panel at the top of the screen. It takes the keyboard when clicked, but never brings the
/// app forward, so the person's own app stays the active one.
final class PillPanel: NSPanel {
    static let width: CGFloat = 520
    private let model: AppModel
    private let frames: FrameBox

    /// The panel's frame in global top-left coordinates, readable from any thread.
    final class FrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var frame = CGRect.null
        func set(_ f: CGRect) { lock.withLock { frame = f } }
        func contains(_ p: CGPoint) -> Bool { lock.withLock { !frame.isNull && frame.contains(p) } }
    }

    init(model: AppModel) {
        self.model = model
        frames = FrameBox()
        super.init(contentRect: CGRect(x: 0, y: 0, width: Self.width, height: 80), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        title = "Claude Skydive"
        let host = NSHostingView(rootView: PillView(model: model) { [weak self] h in self?.fit(h) })
        host.sizingOptions = []
        contentView = host
        let frames = self.frames
        model.engine.isOwnPanel = { frames.contains($0) }
        model.engine.panelAction = { [weak self] in self?.plan(at: $0).action ?? .stop }
        model.engine.movePanelIfSafe = { [weak self] in self?.moveClear(of: $0) ?? false }
        model.engine.hands.isOwnPanel = { frames.contains($0) }
        model.engine.yieldKeyboard = { [weak self] in self?.yieldKeyboard() ?? false }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func note() { frames.set(isVisible ? Overlay.cocoa(frame).insetBy(dx: 10, dy: 10) : .null) }  // flipping is its own inverse

    private func fit(_ height: CGFloat) {
        guard height > 1, abs(height - frame.height) > 0.5 else { return }
        setFrame(CGRect(x: frame.minX, y: frame.maxY - height, width: Self.width, height: height), display: true)
        note()
    }

    func present() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        // Another app's bar may sit in the same spot, and a question hidden behind it would never be answered.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let others = AX.otherFloatingPanels().map { CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height) }
        if let v = screen?.visibleFrame, !isVisible || screen?.frame.intersects(frame) != true || others.contains(where: frame.intersects) {
            var spot = CGRect(x: v.midX - Self.width / 2, y: v.maxY - 2 - frame.height, width: Self.width, height: frame.height)
            for o in others.sorted(by: { $0.maxY > $1.maxY }) where o.intersects(spot) && o.minY - 8 - spot.height > v.midY { spot.origin.y = o.minY - 8 - spot.height }
            setFrameTopLeftPoint(CGPoint(x: spot.minX, y: spot.maxY))
        }
        orderFrontRegardless()
        note()
    }

    /// Moves off `window`, given in global top-left coordinates. The panel floats above ordinary windows, so it must not cover macOS's question.
    func keepClear(of window: CGRect) {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let w = CGRect(x: window.minX, y: top - window.maxY, width: window.width, height: window.height).insetBy(dx: -8, dy: -8)
        guard isVisible, frame.intersects(w), let v = (NSScreen.screens.first { $0.frame.intersects(w) } ?? screen)?.visibleFrame else { return }
        let room = CGSize(width: Self.width, height: max(frame.height, 260))  // the card can grow
        let spots = [CGPoint(x: frame.minX, y: w.minY), CGPoint(x: frame.minX, y: w.maxY + room.height),
                     CGPoint(x: w.minX - room.width, y: frame.maxY), CGPoint(x: w.maxX, y: frame.maxY)]
        guard let spot = spots.first(where: { v.contains(CGRect(x: $0.x, y: $0.y - room.height, width: room.width, height: room.height)) }) else { return }
        setFrameTopLeftPoint(spot)
        note()
    }

    func takeKeyboard() { makeKeyAndOrderFront(nil); note() }

    /// nil checks only the keyboard. For a covered click also require our exact window and a safe destination.
    private func plan(at point: CGPoint?) -> (action: PanelAction, spot: CGRect?) {
        var ownsPoint = true, spot: CGRect?
        if let point {
            ownsPoint = model.isWorking && isVisible && frames.contains(point) && windowNumber > 0 && AX.windowNumber(at: point) == windowNumber
            if ownsPoint, let visible = screen?.visibleFrame {
                spot = Overlay.panelDestination(frame, in: visible, avoiding: AX.otherFloatingPanels().map(Overlay.cocoa))
            }
        }
        let composing = (firstResponder as? NSTextView)?.hasMarkedText() == true
        let action = PanelAction.decide(isKey: isKeyWindow, hasDraft: !model.draft.isEmpty || composing,
                                        question: model.question != nil, access: model.access != nil,
                                        busy: model.engine.hands.isBusy, mouseDown: NSEvent.pressedMouseButtons != 0,
                                        ownsPoint: ownsPoint, hasRoom: point == nil || spot != nil)
        return (action, spot)
    }

    private func moveClear(of point: CGPoint) -> Bool {
        let (action, destination) = plan(at: point)
        guard action == .proceed, let spot = destination else { return false }
        setFrameOrigin(spot.origin)
        return frame == spot && !isKeyWindow && !Overlay.cocoa(frame).contains(point)
    }

    /// Hands typing back to the person's app before Claude types.
    func yieldKeyboard() -> Bool {
        guard isKeyWindow else { return false }
        makeFirstResponder(nil)
        orderOut(nil)  // the only way a non-activating panel gives up the keyboard
        orderFrontRegardless()
        return true
    }

    func dismiss() { orderOut(nil); note() }

    override func setFrameOrigin(_ p: NSPoint) { super.setFrameOrigin(p); note() }

    override func cancelOperation(_ sender: Any?) { if !model.isWorking { model.close() } }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command else { return super.performKeyEquivalent(with: e) }
        switch e.charactersIgnoringModifiers {
        case "d": model.toggleMic(); return true
        case "t": model.toggleTalk(); return true
        case ".": model.stop(); return true
        case "n": model.newConversation(); return true
        // There is no Edit menu in a menu bar app, so the usual shortcuts need passing on.
        case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
        case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
        case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
        default: return super.performKeyEquivalent(with: e)
        }
    }
}

extension Color {
    static let coral = Color(nsColor: InkColor.coral.nsColor)
    static let violet = Color(nsColor: InkColor.violet.nsColor)
}

struct PillView: View {
    @Bindable var model: AppModel
    var onHeight: (CGFloat) -> Void = { _ in }
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Orb(working: model.isWorking, level: model.micOn || model.talk == .on ? CGFloat(min(model.level * 9, 1)) : 0,
                    voice: CGFloat(min(model.claudeLevel * 7, 1)), waiting: model.talk == .starting || model.talkMuted)
                field
                buttons
            }
            .padding(.horizontal, 12)
            .frame(height: 56)
            if let q = model.question { questionView(q) }
            else if let a = model.access { accessView(a) }
            else {
                if !model.reply.isEmpty || !model.hearing.isEmpty { words }
                refusals
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(10)
        .frame(width: PillPanel.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: model.focusRequests) { typing = true }
        .animation(.smooth(duration: 0.18), value: model.question)
        .animation(.smooth(duration: 0.18), value: model.access)
        .animation(.smooth(duration: 0.18), value: model.refused)
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 1) {
            TextField(text: $model.draft, prompt: Text(prompt).foregroundStyle(.secondary)) { Text("Ask Claude") }
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($typing)
                .onSubmit { let t = model.draft; model.draft = ""; model.send(t) }
            if model.isWorking, !model.status.isEmpty, model.question == nil, model.access == nil {  // the card says it better
                HStack(spacing: 5) {
                    if let g = model.guest { Text(g).fontWeight(.medium) }
                    Text(model.status)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel("Status: \(model.status)")
            }
        }
    }

    private var prompt: String {
        if !model.hasAccount && model.guest == nil { return "Connect Claude in Settings to start" }
        if model.talk == .on, model.missedWords { return "Didn’t catch that. Say it again" }
        if model.talk == .on, let p = model.voiceProblem { return p }
        if model.question != nil { return "Or say what to do instead" }
        if model.access != nil { return "Claude is waiting for you" }
        switch model.talk {
        case .starting: return "Starting voice mode…"
        case .on where model.talkMuted: return "Muted. Claude can’t hear you"
        case .on where !model.hearing.isEmpty: return "Hearing you…"
        case .on where model.claudeTalking: return model.canTalkOver ? "Talk over Claude any time" : "Claude can’t hear you while it talks. Esc twice stops it"
        case .on: return model.isWorking ? "Say it to change the plan" : "Listening. Just talk"
        case .off: break
        }
        if model.isWorking { return model.guest == nil ? "Change the plan any time" : "In use by a connected app" }
        if model.micOn { return model.micReady ? "Listening. Just talk" : "Starting the microphone…" }
        return model.prefs.showOnly ? "What should I show you?" : "What should we do?"
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            if model.isTalking {
                Button { model.toggleTalkMute() } label: { Image(systemName: model.talkMuted ? "mic.slash.fill" : "mic.fill") }
                    .buttonStyle(RoundButton(tint: model.talkMuted ? nil : .coral))
                    .help(model.talkMuted ? "Unmute" : "Mute your microphone")
                    .accessibilityLabel(model.talkMuted ? "Unmute" : "Mute")
                Button { model.endTalk() } label: { Image(systemName: "xmark") }
                    .buttonStyle(RoundButton())
                    .help("End voice mode (⌘T)")
                    .accessibilityLabel("End voice mode")
            } else {
                Button { model.toggleMic() } label: { Image(systemName: model.micOn ? "mic.fill" : "mic") }
                    .buttonStyle(RoundButton(tint: model.micOn ? .coral : nil))
                    .help(model.micOn ? "Stop dictating (⌘D)" : "Dictate a request (⌘D)")
                    .accessibilityLabel(model.micOn ? "Stop dictating" : "Dictate")
                if model.draft.isEmpty {
                    Button { model.toggleTalk() } label: { Image(systemName: "waveform") }
                        .buttonStyle(RoundButton(tint: model.isWorking ? nil : .violet))
                        .help("Voice mode: talk with Claude while it works (⌘T)")
                        .accessibilityLabel("Start voice mode")
                }
            }
            if model.isWorking {
                Button { model.stop() } label: { Image(systemName: "stop.fill") }
                    .buttonStyle(RoundButton(tint: .red))
                    .help("Stop (Esc twice)")
                    .accessibilityLabel("Stop")
            } else if !model.draft.isEmpty {
                Button { let t = model.draft; model.draft = ""; model.send(t) } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(RoundButton(tint: .violet))
                    .accessibilityLabel("Send")
            }
        }
    }

    private var words: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if !model.hearing.isEmpty { Text(model.hearing).foregroundStyle(.secondary) }
                if !model.reply.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        if model.phase == .problem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Problem") }
                        Text(model.reply).textSelection(.enabled)
                    }
                }
            }
            .font(.system(size: 14))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 60)
            .padding(.trailing, 20)
            .padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 200)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// What was turned down, with the only way to have it asked again.
    @ViewBuilder private var refusals: some View {
        ForEach(model.refused.filter { $0.requester != .person || model.isWorking }.suffix(3), id: \.self) { r in
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.slash").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("\(r.requester.name) can’t use \(r.bundleID == nil ? "this Mac" : r.appName)").font(.system(size: 13)).lineLimit(2)
                Spacer(minLength: 0)
                Button("Let It Ask Again") { model.letAskAgain(r) }.buttonStyle(CardButton())
                    .help("It will be able to ask you again the next time it tries")
            }
            .padding(.leading, 60).padding(.trailing, 16).padding(.bottom, 12)
        }
    }

    private func questionView(_ q: AppModel.Question) -> some View {
        card("hand.raised.fill", q.text, q.canAnswerInWords ? "Claude won’t go on until you answer." : "You can stop it at any moment: press Esc twice.") {
            Button(q.yes) { model.clicked(true) }.buttonStyle(CardButton(isMain: true))
            Button(q.no) { model.clicked(false) }.buttonStyle(CardButton())
            if q.canAnswerInWords, model.micOn || model.talk == .on {
                Text("or say “go ahead” or “no”").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func accessView(_ a: AppModel.Access) -> some View {
        switch a.stage {
        case .asking, .closed:
            card("lock.open.fill", "Can Claude use \(a.app)?", "macOS is about to ask you. Claude is waiting for your answer.") {
                Button("Don’t Allow") { model.refuseAccess() }.buttonStyle(CardButton())
            }
        case .shown:
            card("lock.open.fill", "Can Claude use \(a.app)?", "Answer in the macOS window: “Allow Until Tomorrow” lets Claude go on, “Not Now” means no.") {
                Button("Show the macOS Window") { model.showMacOSQuestion() }.buttonStyle(CardButton(isMain: true))
                Button("Don’t Allow") { model.refuseAccess() }.buttonStyle(CardButton())
            }
        case .missing:
            card("exclamationmark.lock.fill", "Claude isn’t allowed to use \(a.app) yet",
                 "Claude Skydive couldn’t find the macOS question. In System Settings, Privacy & Security, "
                     + "\(SafetyPolicy.controlPane), click ⓘ next to Claude Skydive. If \(a.app) isn’t listed, add it.") {
                Button("Open System Settings") { model.openAccessibilitySettings() }.buttonStyle(CardButton(isMain: true))
                Button("Ask Again") { model.askMacOSAgain() }.buttonStyle(CardButton())
                Button("Don’t Allow") { model.refuseAccess() }.buttonStyle(CardButton())
            }
        }
    }

    /// Claude has stopped and needs the person, so this stands out from everything else in the panel.
    private func card(_ icon: String, _ title: String, _ detail: String, @ViewBuilder buttons: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(Color.coral, in: .circle).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 17, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(detail).font(.system(size: 13)).foregroundStyle(.primary.opacity(0.8)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) { buttons() }.padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(Color.coral, lineWidth: 2) }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
    }
}

/// The system's glass buttons fade when their window is not the active one, which this panel usually isn't. These never look switched off.
struct CardButton: ButtonStyle {
    var isMain = false
    func makeBody(configuration c: Configuration) -> some View {
        c.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isMain ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(isMain ? AnyShapeStyle(Color(red: 0.42, green: 0.30, blue: 0.88)) : AnyShapeStyle(.primary.opacity(0.14)), in: .capsule)
            .contentShape(.capsule)
            .opacity(c.isPressed ? 0.6 : 1)
    }
}

struct RoundButton: ButtonStyle {
    var tint: Color?
    func makeBody(configuration c: Configuration) -> some View {
        c.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tint == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .frame(width: 32, height: 32)
            .background(Circle().fill(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary.opacity(0.10))))
            .contentShape(Circle())
            .opacity(c.isPressed ? 0.6 : 1)
    }
}

/// The app's mark, with rings that spread while Claude works. It swells coral with the person's voice and violet with Claude's.
struct Orb: View {
    var working: Bool
    var level: CGFloat
    var voice: CGFloat = 0
    /// Not listening: starting up, or muted.
    var waiting = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !working || still)) { t in
            let time = working && !still ? t.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                if working {
                    ForEach(0..<2, id: \.self) { i in
                        let p = still ? 0.5 : (time / 1.6 + Double(i) / 2).truncatingRemainder(dividingBy: 1)
                        Circle().stroke(Color.coral.opacity(0.75 * (1 - p)), lineWidth: 2).scaleEffect(0.85 + p * 0.5)
                    }
                }
                Circle().fill(Color.violet.opacity(0.45)).scaleEffect(1 + voice * 0.45)
                Circle().fill(Color.coral.opacity(0.35)).scaleEffect(1 + level * 0.35)
                Image(nsImage: Self.mark).resizable().clipShape(Circle()).saturation(waiting ? 0 : 1).opacity(waiting ? 0.6 : 1)
            }
        }
        .frame(width: 36, height: 36)
        .accessibilityHidden(true)
    }
    static let mark = Logo.iconImage(72)
}
