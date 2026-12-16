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

    func takeKeyboard() { makeKeyAndOrderFront(nil); note() }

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
                Orb(working: model.isWorking, level: model.micOn ? CGFloat(min(model.level * 9, 1)) : 0)
                field
                buttons
            }
            .padding(.horizontal, 12)
            .frame(height: 56)
            if let q = model.question { questionView(q) }
            else if !model.reply.isEmpty || !model.hearing.isEmpty { words }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(10)
        .frame(width: PillPanel.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: model.focusRequests) { typing = true }
        .animation(.smooth(duration: 0.18), value: model.question)
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 1) {
            TextField(text: $model.draft, prompt: Text(prompt).foregroundStyle(.secondary)) { Text("Ask Claude") }
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($typing)
                .onSubmit { let t = model.draft; model.draft = ""; model.send(t) }
            if model.isWorking, !model.status.isEmpty {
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
        if model.question != nil { return "Or say what to do instead" }
        if model.isWorking { return model.guest == nil ? "Change the plan any time" : "In use by a connected app" }
        if model.micOn { return model.micReady ? "Listening. Just talk" : "Starting the microphone…" }
        return "What should we do?"
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            Button { model.toggleMic() } label: { Image(systemName: model.micOn ? "mic.fill" : "mic") }
                .buttonStyle(RoundButton(tint: model.micOn ? .coral : nil))
                .help(model.micOn ? "Stop listening (⌘D)" : "Talk to Claude (⌘D)")
                .accessibilityLabel(model.micOn ? "Stop listening" : "Talk to Claude")
            if model.isWorking {
                Button { model.stop() } label: { Image(systemName: "stop.fill") }
                    .buttonStyle(RoundButton(tint: .red))
                    .help("Stop (Esc twice)")
                    .accessibilityLabel("Stop")
            } else {
                Button { let t = model.draft; model.draft = ""; model.send(t) } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(RoundButton(tint: model.draft.isEmpty ? nil : .violet))
                    .disabled(model.draft.isEmpty)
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

    private func questionView(_ q: AppModel.Question) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(q.text).font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(q.yes) { model.clicked(true) }.buttonStyle(.glassProminent).tint(.violet)
                Button(q.no) { model.clicked(false) }.buttonStyle(.glass)
                if q.canAnswerInWords, model.micOn {
                    Text("or say “go ahead” or “no”").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, 60)
        .padding(.trailing, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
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

/// The app's mark, with rings that spread while Claude works and swell with the person's voice.
struct Orb: View {
    var working: Bool
    var level: CGFloat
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
                Circle().fill(Color.coral.opacity(0.35)).scaleEffect(1 + level * 0.35)
                Image(nsImage: Self.mark).resizable().clipShape(Circle())
            }
        }
        .frame(width: 36, height: 36)
        .accessibilityHidden(true)
    }
    static let mark = Logo.iconImage(72)
}
