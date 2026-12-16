import Foundation
import Testing
@testable import SkydiveCore

@Suite struct Geometry {
    @Test func mapsPictureToScreen() {
        let m = DisplayMapper(image: Size(1366, 887), display: Rect(1512, -100, 1512, 982))
        let p = m.toScreen(Point(683, 443.5))
        #expect(abs(p.x - (1512 + 756)) < 0.01 && abs(p.y - (-100 + 491)) < 0.01)
        let back = m.toImage(p)
        #expect(abs(back.x - 683) < 0.01 && abs(back.y - 443.5) < 0.01)
    }
    @Test func edgesStayOnTheirDisplay() {
        let m = DisplayMapper(image: Size(1000, 500), display: Rect(0, 0, 2000, 1000))
        #expect(m.toScreen(Point(1000, 500)) == Point(1999.5, 999.5))
        #expect(m.toScreen(Point(0, 0)) == Point(0.5, 0.5))
        #expect(m.isInside(Point(1000, 500)) && !m.isInside(Point(1001, 5)) && !m.isInside(Point(-1, 5)))
    }
    @Test(arguments: [Size(1512, 982), Size(3440, 1440), Size(5120, 1440), Size(1080, 1920), Size(6016, 3384), Size(800, 600)], [1366.0, 1920, 2576, 9000])
    func picturesAlwaysFitTheLimits(display: Size, edge: Double) {
        let s = ImageLimits.pictureSize(for: display, longEdge: edge)
        #expect(max(s.width, s.height) <= 2576)
        #expect(ImageLimits.visualTokens(s) <= 4784)
        #expect(s.width <= display.width && s.height <= display.height)
        #expect(abs(s.width / s.height - display.width / display.height) < 0.01)
    }
}

@Suite struct Keys {
    @Test func parsesChords() throws {
        #expect(try KeyChord.parse("cmd+shift+t") == KeyChord(key: .character("t"), modifiers: [.command, .shift]))
        #expect(try KeyChord.parse("super+c") == KeyChord(key: .character("c"), modifiers: .command))
        #expect(try KeyChord.parse("Return").isReturn)
        #expect(try KeyChord.parse("ctrl+Up") == KeyChord(key: .code(126, name: "Up"), modifiers: .control))
        #expect(try KeyChord.parse("F5") == KeyChord(key: .code(96, name: "F5")))
        #expect(try KeyChord.parse("cmd++") == KeyChord(key: .character("+"), modifiers: .command))
        #expect(try KeyChord.parse("+") == KeyChord(key: .character("+")))
        #expect(try KeyChord.parse("shift") == KeyChord(key: .none, modifiers: .shift))
        #expect(try KeyChord.parse("BackSpace").isBackwardDelete)
        #expect(try KeyChord.parse("cmd+Page_Down").label == "⌘Page Down")
        #expect(try KeyChord.parse("ArrowLeft") == KeyChord.parse("Left"))
    }
    @Test(arguments: ["", "  ", "cmd+banana", "banana+c", "a+b"]) func rejectsNonsense(_ s: String) {
        #expect(throws: ActionError.self) { try KeyChord.parse(s) }
    }
}

@Suite struct Actions {
    func parse(_ name: String, _ json: String) throws -> ComputerAction { try .parse(name: name, input: .parse(json)) }

    @Test func parsesEveryMember() throws {
        #expect(try parse("left_click", #"{"coordinate":[10,20]}"#) == .click(button: .left, count: 1, at: Point(10, 20), modifiers: []))
        #expect(try parse("left_click", #"{"coordinate":[10,20],"text":"shift+cmd"}"#) == .click(button: .left, count: 1, at: Point(10, 20), modifiers: [.shift, .command]))
        #expect(try parse("double_click", "{}") == .click(button: .left, count: 2, at: nil, modifiers: []))
        #expect(try parse("triple_click", #"{"coordinate":[1,2]}"#) == .click(button: .left, count: 3, at: Point(1, 2), modifiers: []))
        #expect(try parse("left_click_drag", #"{"start_coordinate":[1,2],"coordinate":[3,4]}"#) == .drag(from: Point(1, 2), to: Point(3, 4), modifiers: []))
        #expect(try parse("scroll", #"{"coordinate":[1,2],"scroll_direction":"down","scroll_amount":5}"#) == .scroll(.down, amount: 5, at: Point(1, 2), modifiers: []))
        #expect(try parse("zoom", #"{"region":[0,0,100,50]}"#) == .zoom(x0: 0, y0: 0, x1: 100, y1: 50))
        #expect(try parse("key", #"{"text":"Down","repeat":4}"#) == .key(try .parse("Down"), times: 4))
        #expect(try parse("hold_key", #"{"text":"shift","duration":2}"#) == .hold(try .parse("shift"), seconds: 2))
        #expect(try parse("wait", #"{"duration":900}"#) == .wait(seconds: 30))
        for n in ComputerAction.names {
            #expect(throws: Never.self) { _ = try parse(n, #"{"coordinate":[1,2],"start_coordinate":[1,2],"text":"shift","duration":1,"scroll_direction":"up","region":[0,0,5,5]}"#) }
        }
    }
    @Test(arguments: [("left_click", #"{"coordinate":[10]}"#), ("left_click", #"{"coordinate":"10,20"}"#), ("mouse_move", "{}"), ("type", "{}"),
                      ("scroll", #"{"scroll_direction":"sideways"}"#), ("zoom", #"{"region":[9,9,1,1]}"#), ("wait", #"{"duration":-1}"#),
                      ("left_click", #"{"text":"banana"}"#), ("format_disk", "{}")])
    func rejectsBadInput(_ name: String, _ json: String) { #expect(throws: ActionError.self) { try parse(name, json) } }

    @Test func parsesDrawings() throws {
        let d = try Drawing.parse(.parse(#"{"shapes":[{"kind":"circle","box":[10,10,30,20]},{"kind":"arrow","from":[0,0],"to":[5,5]},{"kind":"label","text":"Here","at":[1,2]},{"kind":"box","box":[30,20,10,10]}],"color":"mint","clear":true}"#))
        #expect(d.shapes.count == 4 && d.color == .mint && d.clearsFirst)
        #expect(d.shapes[0] == .circle(center: Point(20, 15), radius: 16))
        #expect(d.shapes[3] == .box(Rect(10, 10, 20, 10)))
        #expect(try Drawing.parse(["clear": true]).shapes.isEmpty)
        for bad in ["{}", #"{"shapes":[]}"#, #"{"shapes":[{"kind":"star"}]}"#, #"{"shapes":[{"kind":"line","points":[[1,2]]}]}"#, #"{"shapes":[{"kind":"label","at":[1,2]}]}"#] {
            #expect(throws: ActionError.self) { try Drawing.parse(.parse(bad)) }
        }
    }
}

@Suite struct Streams {
    @Test func joinsServerSentEvents() {
        var p = SSEParser()
        #expect(p.line("event: ping") == nil)
        #expect(p.line("data: {\"a\":") == nil)
        #expect(p.line("data: 1}") == nil)
        #expect(p.line("") == "{\"a\":\n1}")
        #expect(p.line("") == nil)
        #expect(p.line(": comment") == nil)
    }

    /// However the JSON is cut up, the text that comes out is the same, and nothing comes out half done.
    @Test(arguments: ["Hello there", "Line one\nLine two\ttabbed", "Quotes \" and \\ slashes / ok", "Emoji 🪂👩‍👩‍👧 and é ü 日本語", "", "\u{0001}ctl", "ends with backslash \\"])
    func typesWhileJSONArrives(_ text: String) throws {
        for before in ["", #""note":"x \"text\": y","#] {
            for escaped in [false, true] {
                var body = String(decoding: try JSONValue.string(text).encoded(), as: UTF8.self)
                if escaped { body = "\"" + text.utf16.map { String(format: "\\u%04x", $0) }.joined() + "\"" }
                let json = Array(("{" + before + "\"text\": " + body + ",\"z\":1}").unicodeScalars)
                for size in [1, 2, 3, 5, 7, 11, 400] {
                    var f = StreamingStringField(key: "text")
                    var out = ""
                    for i in stride(from: 0, to: json.count, by: size) {
                        var piece = String.UnicodeScalarView()
                        piece.append(contentsOf: json[i..<min(i + size, json.count)])
                        out += f.append(String(piece))
                    }
                    #expect(out == text && f.finished, "size \(size) escaped \(escaped)")
                }
            }
        }
    }

    func feed(_ steps: [FakeClaude.Step]) throws -> (MessageAssembler, [MessageAssembler.Output]) {
        var a = MessageAssembler(), out: [MessageAssembler.Output] = []
        for case .event(let e) in steps { out += try a.apply(e) }
        return (a, out)
    }

    @Test func reportsEachCallAsItFinishes() throws {
        let (a, out) = try feed(FakeClaude.reply([FakeClaude.thinking(), FakeClaude.text("On it."), FakeClaude.computer("a", "left_click", ["coordinate": [5, 6]]),
                                                  FakeClaude.computer("b", "type", ["text": "hi there"], pieces: 8)]))
        #expect(out.first == .text("On it."))
        let calls = out.compactMap { if case .call(let c) = $0 { return c }; return nil }
        #expect(calls.map(\.id) == ["a", "b"] && calls[0].toolset == "computer" && calls[0].input?["coordinate"] == [5, 6])
        let typed = out.compactMap { if case .typing(_, let t) = $0 { return t }; return nil }
        #expect(typed.joined() == "hi there" && typed.count > 1)
        #expect(a.stopReason == "tool_use" && a.content.count == 4 && a.usage.input == 100 && a.usage.output == 20)
        #expect(a.content[0]["signature"] == "sig")
    }
    @Test func brokenArgumentsAreReportedNotGuessed() throws {
        let block: FakeClaude.Block = (["type": "tool_use", "id": "x", "name": "left_click", "toolset_name": "computer", "input": [:]],
                                       [["type": "input_json_delta", "partial_json": "{\"coordinate\":[1,"]])
        let (_, out) = try feed(FakeClaude.reply([block]))
        #expect(out == [.call(ToolCall(id: "x", name: "left_click", toolset: "computer", input: nil))])
    }
    @Test func keepsUnknownBlocksAndDropsEmptyReplies() throws {
        let odd: FakeClaude.Block = (["type": "fallback", "from": ["model": "a"], "to": ["model": "b"]], [])
        #expect(try feed(FakeClaude.reply([odd, FakeClaude.text("Hi")])).0.content[0]["to"]?["model"] == "b")
        #expect(try feed(FakeClaude.reply([FakeClaude.thinking()])).0.content.isEmpty)
        #expect(try feed(FakeClaude.reply([FakeClaude.text("  ")])).0.content.isEmpty)
    }
    @Test func streamErrorsThrow() {
        var a = MessageAssembler()
        #expect(throws: ModelError.self) { try a.apply(["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]]) }
    }
    @Test func errorsReadWell() {
        #expect(ModelError.api(status: 401, type: "authentication_error", message: "x", retryAfter: nil).friendly.contains("sign-in or API key"))
        #expect(ModelError.api(status: 400, type: "invalid_request_error", message: "Your credit balance is too low", retryAfter: nil).friendly.contains("credits"))
        #expect(ModelError.api(status: 0, type: "overloaded_error", message: "x", retryAfter: nil).isRetryable)
        #expect(!ModelError.api(status: 400, type: "invalid_request_error", message: "x", retryAfter: nil).isRetryable)
    }
}

@Suite struct Safety {
    let p = SafetyPolicy()
    let click = ComputerAction.click(button: .left, count: 1, at: Point(1, 1), modifiers: [])
    func t(_ bundle: String, _ role: String = "AXButton", _ label: String = "", secure: Bool = false) -> TargetInfo {
        TargetInfo(appName: "App", bundleID: bundle, role: role, label: label, isSecure: secure)
    }
    func kind(_ r: Review) -> String { switch r { case .allow: return "allow"; case .ask: return "ask"; case .block: return "block" } }

    @Test(arguments: [("Send", true), ("Send message to Ana", true), ("Delete", true), ("Empty Trash…", true), ("Don’t Save", true), ("Pay $40.00", true),
                      ("Place your order", true), ("How to send a parcel", false), ("Sender settings", false), ("Open", false), ("Cancel", false), ("", false),
                      ("Post", true), ("Postcards", false), ("Save", false), ("Accept all cookies", true)])
    func spotsRiskyButtons(_ label: String, _ risky: Bool) {
        #expect(kind(p.review(click, target: t("com.example.app", "AXButton", label))) == (risky ? "ask" : "allow"))
    }
    @Test func blocksPasswordsAndBlockedApps() throws {
        #expect(kind(p.review(.type("hunter2"), target: t("com.apple.Safari", "AXTextField", secure: true))) == "block")
        #expect(kind(p.review(.key(try .parse("a"), times: 1), target: t("x", "AXTextField", secure: true))) == "block")
        #expect(kind(p.review(.key(try .parse("Tab"), times: 1), target: t("x", "AXTextField", secure: true))) == "allow")
        #expect(kind(p.review(click, target: t("com.1password.1password"))) == "block")
        #expect(kind(p.review(click, target: t("com.anthropic.claudefordesktop"))) == "block")
        #expect(kind(p.review(click, target: t("dev.claudeskydive.app"))) == "block")
        #expect(kind(p.review(.screenshot, target: t("com.1password.1password"))) == "allow")
        // Turning questions off never removes a block.
        let relaxed = SafetyPolicy(asksBeforeRiskyActions: false)
        #expect(kind(relaxed.review(click, target: t("com.apple.Passwords"))) == "block")
        #expect(kind(relaxed.review(click, target: t("x", "AXButton", "Delete"))) == "allow")
        #expect(kind(relaxed.review(.type("a"), target: t("x", secure: true))) == "block")
    }
    @Test func returnAsksWhereItSendsOrRuns() throws {
        let ret = ComputerAction.key(try .parse("Return"), times: 1), cmdRet = ComputerAction.key(try .parse("cmd+Return"), times: 1)
        #expect(kind(p.review(ret, target: t("com.apple.Terminal", "AXTextArea"))) == "ask")
        #expect(kind(p.review(ret, target: t("com.tinyspeck.slackmacgap", "AXTextArea"))) == "ask")
        #expect(kind(p.review(ret, target: t("com.google.Chrome", "AXTextArea"))) == "ask")
        #expect(kind(p.review(ret, target: t("com.google.Chrome", "AXTextField"))) == "allow")
        #expect(kind(p.review(cmdRet, target: t("com.google.Chrome", "AXTextField"))) == "ask")
        #expect(kind(p.review(ret, target: t("com.apple.Notes", "AXTextArea"))) == "allow")
        #expect(kind(p.review(ret, target: t("com.apple.mail", "AXTextArea"))) == "allow")
        #expect(kind(p.review(.key(try .parse("cmd+shift+d"), times: 1), target: t("com.apple.mail", "AXTextArea"))) == "ask")
        #expect(kind(p.review(.type("rm -rf x\n"), target: t("com.mitchellh.ghostty", "AXTextArea"))) == "ask")
        #expect(kind(p.review(.type("ls"), target: t("com.mitchellh.ghostty", "AXTextArea"))) == "allow")
        #expect(kind(p.review(.type("hello\n"), target: t("com.apple.MobileSMS", "AXTextField"))) == "ask")
        #expect(kind(p.review(.key(try .parse("cmd+option+BackSpace"), times: 1), target: t("com.apple.finder", "AXGroup"))) == "ask")
        #expect(kind(p.review(click, target: t("com.apple.systempreferences", "AXSwitch", "Accessibility"))) == "ask")
    }
    @Test func readsAnswers() {
        #expect(SafetyPolicy.answer("Yes.") == true && SafetyPolicy.answer("go ahead!") == true)
        #expect(SafetyPolicy.answer("No") == false && SafetyPolicy.answer("Don’t") == false)
        #expect(SafetyPolicy.answer("yes but change the subject first") == nil && SafetyPolicy.answer("") == nil)
        #expect(SafetyPolicy.spokenAnswer("Yes, go ahead.") == true && SafetyPolicy.spokenAnswer("yes") == nil && SafetyPolicy.spokenAnswer("No!") == false)
    }
}
