import AppKit
import ScreenCaptureKit
import SkydiveCore
import SkydiveMac
import SwiftUI

/// Command line helpers for setting up, building and testing. None of them touch other apps, and only the last one uses the network.
///   --doctor [--json]      say whether the app is ready to work, and what to fix if not; exits 0 when it is
///   --print-config         print the lines that connect Claude Code and Claude Desktop
///   --icon <folder>        write the icon files
///   --pictures <folder>    photograph the app's own windows in each state
///   --hear <audio file>    run a recording through speech recognition and print what was heard
///   --converse <folder>    rehearse voice mode against its checklist, with a stand-in room, Mac and Claude
///   --time-claude <folder> --pay   measure how long Claude takes to answer; costs about $1
enum QA {
    @MainActor static func run(_ args: [String]) -> Bool {
        switch args.dropFirst().first {
        case "--doctor": doctor(json: args.contains("--json"))
        case "--print-config":
            print("Claude Code: run this once in Terminal\n\(SettingsView.codeCommand)\n\n"
                + "Claude Desktop: add this to claude_desktop_config.json, then reopen it\n\(SettingsView.desktopConfig)\n\n"
                + "Then turn on “Let Claude Desktop and Claude Code connect” in Claude Skydive’s Settings, Connect.")
            exit(0)
        case "--time-claude" where args.count >= 3:
            start { await TimeClaude.run(URL(fileURLWithPath: args[2]), pay: args.contains("--pay")) }
            return true
        default: break
        }
        guard args.count == 3 else { return false }
        let out = URL(fileURLWithPath: args[2])
        switch args[1] {
        case "--icon":
            for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                               ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
                try? Logo.png(px)?.write(to: out.appendingPathComponent("icon_\(name).png"))
            }
            return true
        case "--pictures": start { await pictures(out) }; return true
        case "--converse": start { await Rehearse.run(out) }; return true
        case "--hear":
            start {
                let began = ContinuousClock.now
                let ears = Ears(locale: Locale(identifier: "en-US")) { e in
                    switch e {
                    case .hearing(let t): print(String(format: "%.2fs  … %@", (ContinuousClock.now - began).seconds, t))
                    case .heard(let t): print(String(format: "%.2fs  HEARD: %@", (ContinuousClock.now - began).seconds, t))
                    case .failed(let m): print("FAILED: \(m)")
                    default: break
                    }
                }
                do { try await ears.transcribe(file: out) } catch { print("FAILED: \((error as? ActionError)?.message ?? "\(error)")") }
                ears.stop()
            }
            return true
        default: return false
        }
    }

    /// macOS gives the permissions to the app, not to the Terminal this runs in, so the open app is asked what it has.
    private static func doctor(json: Bool) -> Never {
        let file = Readiness.url(in: LocalServer.folder)
        func written() -> Date? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date }
        let me = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "dev.claudeskydive.app")
            .contains { $0.processIdentifier != me }
        if running {
            let before = written()
            DistributedNotificationCenter.default().postNotificationName(AppModel.readinessAsked, object: nil, userInfo: nil, deliverImmediately: true)
            for _ in 0..<30 where written() == before { usleep(50_000) }
        }
        let result = Doctor.result(Readiness.read(from: file), running: running)
        print(json ? Doctor.json(result) : Doctor.text(result))
        exit(result.ready ? 0 : 1)
    }

    @MainActor private static func start(_ work: @escaping @MainActor () async -> Void) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { await work(); exit(0) }
        app.run()
    }

    @MainActor private static func pictures(_ folder: URL) async {
        let m = AppModel(live: false, prefs: Prefs())
        // SKYDIVE_ONLY=voice,settings-2 takes only the pictures whose names contain one of these.
        let only = ProcessInfo.processInfo.environment["SKYDIVE_ONLY"]?.split(separator: ",").map(String.init)
        func shoot(_ name: String, _ w: NSWindow) async {
            if let only, !only.contains(where: name.contains) { return }
            w.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(1400))
            // An app may photograph its own windows without Screen Recording permission.
            do {
                let content = try await SCShareableContent.currentProcess
                guard let s = content.windows.first(where: { $0.windowID == CGWindowID(w.windowNumber) }) else { return print("\(name): window not found") }
                let c = SCStreamConfiguration()
                c.width = Int(s.frame.width * 2); c.height = Int(s.frame.height * 2)
                c.showsCursor = false
                let i = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: s), configuration: c)
                try NSBitmapImageRep(cgImage: i).representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
                print("\(name): \(Int(s.frame.width))x\(Int(s.frame.height))")
            } catch { print("\(name): \(error.localizedDescription) window=\(w.frame) visible=\(w.isVisible) screen=\(String(describing: w.screen?.frame)) space=\(w.isOnActiveSpace)") }
        }
        let panel = PillPanel(model: m)
        panel.present()
        for dark in [false, true] {
            let tail = dark ? "-dark" : ""
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            m.pose(phase: .idle); await shoot("panel-idle" + tail, panel)
            m.pose(phase: .working, status: "Typing", request: "x", reply: "I’ll add those three dates to your calendar, starting with the dentist."); await shoot("panel-working" + tail, panel)
            m.pose(phase: .working, status: "Waiting for you", question: .init(text: "Click “Send” in Mail?"), mic: true); await shoot("panel-question" + tail, panel)
            let spotify = { (s: AccessQuestion.Stage) in m.pose(phase: .working, status: "Waiting for you to allow Spotify", access: .init(app: "Spotify", stage: s)) }
            spotify(.shown(.zero)); await shoot("panel-allow-app" + tail, panel)
            spotify(.missing); await shoot("panel-allow-app-missing" + tail, panel)
            m.pose(phase: .idle, question: .init(text: "Let “Claude Code” see and use this Mac until it disconnects?", yes: "Allow", no: "Don’t allow", canAnswerInWords: false)); await shoot("panel-connect" + tail, panel)
            let code = Requester(id: "1", name: "Claude Code")
            m.pose(phase: .done, reply: "Stopped.", refused: [Refusal(requester: code, app: TargetInfo(appName: "Spotify", bundleID: "com.spotify.client")), Refusal(requester: code)]); await shoot("panel-refused" + tail, panel)
            m.pose(phase: .idle, mic: true, hearing: "Find the cheapest flight to Denver on"); await shoot("panel-listening" + tail, panel)
            m.pose(phase: .idle, talk: .starting); await shoot("panel-voice-starting" + tail, panel)
            m.pose(phase: .idle, talk: .on); await shoot("panel-voice-listening" + tail, panel)
            m.pose(phase: .idle, hearing: "Instead of the browser, use", talk: .on); await shoot("panel-voice-hearing" + tail, panel)
            m.pose(phase: .idle, talk: .on, missed: true); await shoot("panel-voice-missed" + tail, panel)
            m.pose(phase: .working, status: "Looking", request: "x", talk: .on); await shoot("panel-voice-thinking" + tail, panel)
            m.pose(phase: .working, status: "Clicking", request: "x", reply: "The browser is open. Looking for the page now.", talk: .on, speaking: true); await shoot("panel-voice-speaking" + tail, panel)
            m.pose(phase: .done, reply: "Tuesday is free.", talk: .on, speaking: true, talkOver: false); await shoot("panel-voice-turns" + tail, panel)
            m.pose(phase: .working, status: "Waiting for you", request: "x", question: .init(text: "Click “Send” in Mail?"), talk: .on); await shoot("panel-voice-question" + tail, panel)
            m.pose(phase: .done, reply: "It’s in Notes now.", talk: .on, muted: true); await shoot("panel-voice-muted" + tail, panel)
            m.pose(phase: .problem, reply: "You’ve hit your Claude API rate limit. Try again in a moment."); await shoot("panel-problem" + tail, panel)
            m.pose(phase: .done, reply: String(repeating: "A long answer that goes on for a while to check that it scrolls. ", count: 14)); await shoot("panel-long" + tail, panel)
        }
        m.pose(phase: .idle)
        panel.dismiss()
        func window(_ v: some View) -> NSWindow {
            let w = NSWindow(contentViewController: NSHostingController(rootView: v))
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            return w
        }
        for tab in 0..<4 {
            if tab == 3 { m.prefs.extraBlockedApps = [:] }
            let w = window(SettingsView(model: m, tab: tab)); w.title = "Claude Skydive Settings"
            await shoot("settings-\(tab)", w); w.close()
        }
        m.prefs.voiceFrom = .elevenLabs
        let cloud = window(SettingsView(model: m, tab: 2)); cloud.title = "Claude Skydive Settings"
        await shoot("settings-2-elevenlabs", cloud); cloud.close()
        m.prefs.voiceFrom = .mac
        m.pose(phase: .idle, account: .none)
        let s = window(SetupView(model: m, fixed: [.accessibility: true, .screen: false])); s.title = "Set Up"
        await shoot("setup", s); s.close()
        // The drawing layer, over a plain backdrop.
        let sheet = NSWindow(contentRect: CGRect(x: 200, y: 200, width: 900, height: 560), styleMask: .borderless, backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.backgroundColor = NSColor(white: 0.95, alpha: 1)
        let v = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 560))
        sheet.contentView = v
        let top = InkRenderer.topLeftLayer(in: v)
        let shapes: [(SkydiveCore.Shape, InkColor)] = [(.circle(center: Point(160, 150), radius: 60), .coral), (.box(Rect(300, 90, 180, 110)), .sky), (.arrow(from: Point(700, 360), to: Point(250, 180)), .violet),
                                           (.highlight(Rect(560, 110, 240, 40)), .sun), (.line([Point(90, 400), Point(200, 340), Point(300, 420), Point(420, 350)]), .mint),
                                           (.label("Click here first, then choose the folder you want to share", at: Point(610, 380)), .violet), (.label("Edge label", at: Point(890, 555)), .coral)]
        for (shape, color) in shapes {
            InkRenderer.layers(for: shape, color: color.nsColor, scale: 1, canvas: v.bounds.size, contentsScale: 2, delay: 0).forEach { top.addSublayer($0) }
        }
        await shoot("ink", sheet)
    }
}
