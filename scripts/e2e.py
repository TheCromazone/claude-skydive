#!/usr/bin/env python3
"""Drives the real app against the Skydive Playground window and nothing else, through the same relay Claude Code uses.

Needs: the app running with both permissions and "Let Claude Desktop and Claude Code connect" turned on.
A person has to press Allow once, then answer two questions (No to Delete, Yes to Send). Hands off otherwise.
With --by-hand they also move the real mouse and press Esc twice on the real keyboard at the end.
Usage: scripts/e2e.py <folder for pictures and logs> [--by-hand]
"""
import base64, ctypes, json, re, subprocess, sys, time
from pathlib import Path

root = Path(__file__).resolve().parent.parent
out = Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
log = out / "playground.log"
passed, failed = [], []

def display_width():
    """How wide the main display is, in points. Pictures are a scaled copy of it, so this turns their pixels into points."""
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cg.CGMainDisplayID.restype = ctypes.c_uint32
    cg.CGDisplayPixelsWide.argtypes, cg.CGDisplayPixelsWide.restype = [ctypes.c_uint32], ctypes.c_size_t
    return cg.CGDisplayPixelsWide(cg.CGMainDisplayID())
wide = display_width()

def check(name, ok, detail=""):
    (passed if ok else failed).append(name)
    print(("  ok    " if ok else "  FAIL  ") + name + (f"  ({detail})" if detail else ""), flush=True)

play = subprocess.Popen([str(root / "dist/Skydive Playground.app/Contents/MacOS/Skydive Playground"), str(log)])
installed = Path("/Applications/Claude Skydive.app")
app_path = installed if installed.exists() else root / "dist/Claude Skydive.app"
relay = subprocess.Popen([str(app_path / "Contents/Helpers/skydive-mcp")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
n = 0
def rpc(method, params):
    global n; n += 1
    relay.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n"); relay.stdin.flush()
    line = relay.stdout.readline()
    if not line: sys.exit("The app closed the connection. Is it running, with connections turned on?")
    return json.loads(line)["result"]
shots = 0
def call(tool, **args):
    global shots
    t = time.time(); r = rpc("tools/call", {"name": tool, "arguments": args}); took = time.time() - t
    text = "\n".join(c["text"] for c in r["content"] if c["type"] == "text")
    for c in r["content"]:
        if c["type"] == "image": shots += 1; (out / f"{shots:02d}-{tool}.jpg").write_bytes(base64.b64decode(c["data"]))
    return text, r.get("isError", False), took
def front():
    asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()
    return subprocess.run(["lsappinfo", "info", "-only", "bundleid", asn], capture_output=True, text=True).stdout
def bring_forward():
    """Puts the practice window in front once, right after Allow. Later on, losing the front stops the test."""
    subprocess.run(["open", str(root / "dist/Skydive Playground.app")])
    for _ in range(30):
        if "dev.claudeskydive.playground" in front(): return
        time.sleep(.1)
    sys.exit("Stopped: the practice window didn't come to the front.")
def act(*steps):
    # Stay inside the practice window: never send a click or a key while another app is in front.
    if "dev.claudeskydive.playground" not in front(): sys.exit("Stopped: the practice window is no longer in front.")
    text, err, took = call("act", steps=list(steps))
    # A no from the person ends the test. It must never try the same thing again.
    if err and ("did not allow Claude Skydive" in text or "stopped this client" in text): sys.exit("Stopped: " + text.splitlines()[0])
    return text, err, took
def read_controls():
    step = {"action": "read_controls"}
    text, err, took = act(step)
    # Only a grant for this app invalidates the first read and warrants one fresh attempt.
    if err and text.startswith("1. read_controls: macOS allowed Skydive Playground. This step and the rest of the batch were skipped."):
        text, err, retry = act(step)
        took += retry
    return text, err, took
def cover(kind, x, y):
    """A small window of another program over a point of the picture. "through" lets clicks pass, "solid" and the invisible "glass" take them."""
    k = wide / w
    p = subprocess.Popen([str(root / ".build/release/SkydivePlayground"), "--cover", kind, str(x * k - 14), str(y * k - 14), "28", "28"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    p.stdout.readline(); time.sleep(.4)
    return p
def tail(since): return log.read_text()[since:]
def size(): return len(log.read_text())

try:
    time.sleep(1.5)
    rpc("initialize", {"protocolVersion": "2025-06-18", "clientInfo": {"name": "Skydive end-to-end test"}})
    print("Press Allow in the panel at the top of the screen.", flush=True)
    text, err, took = call("look")
    if err: sys.exit(text)
    bring_forward(); time.sleep(.6)
    text, err, took = call("look"); print(text); check("look returns a picture", not err and shots == 2, f"{took:.2f}s")
    w, h = map(int, re.search(r"Picture (\d+)x(\d+)", text).groups())

    print("If macOS asks whether Claude Skydive may control Skydive Playground, choose Allow Until Tomorrow.", flush=True)
    text, err, took = read_controls(); print(f"waited {took:.1f}s for the controls", flush=True)
    if err: sys.exit(text)
    (out / "controls.txt").write_text(text)
    at = {}
    for role, x, y, label in re.findall(r'(\w+) \[(-?\d+), (-?\d+)\](?: "([^"]*)")?', text):
        at.setdefault(f"{role}:{label}", [int(x), int(y)]); at.setdefault(role, [int(x), int(y)])
    check("read_controls lists the window", all(k in at for k in ["Button:Count", "Button:Send", "Button:Delete"]), f"{len(at)} names")
    if failed: sys.exit(text)  # nothing after this can work without them
    check("password value is not exposed", "Password" not in text or "hidden" in text)
    name, pad_like = at.get("TextField:Name") or at["TextField"], None

    s = size(); text, err, took = act({"action": "left_click", "coordinate": at["Button:Count"]}); time.sleep(.2)
    check("click presses a button", "button Count" in tail(s), f"{took:.2f}s with new picture")
    if failed: sys.exit(text)

    s = size(); words = "Héllo, wörld! 🪂 \"quotes\" & 100% — ok"
    text, err, took = act({"action": "left_click", "coordinate": name}, {"action": "type", "text": words}); time.sleep(.2)
    check("click then type, accents and emoji", f"field name={words}" in tail(s), f"{took:.2f}s")
    s = size(); act({"action": "key", "text": "cmd+a"}, {"action": "key", "text": "BackSpace"}, {"action": "type", "text": "short"}); time.sleep(.2)
    check("shortcuts select and replace", tail(s).rstrip().endswith("field name=short"))
    s = size(); act({"action": "key", "text": "shift+Left", "repeat": 3}, {"action": "type", "text": "X"}); time.sleep(.2)
    check("shift-arrow selects with repeat", "field name=shX" in tail(s))

    s = size(); words = "e\u0301 \U0001F44D\U0001F3FD \U0001F1E8\U0001F1E6 \U0001F469\u200D\U0001F469\u200D\U0001F467 \u6F22\u5B57 \u041F\u0440\u0438\u0432\u0435\u0442"
    act({"action": "key", "text": "cmd+a"}, {"action": "type", "text": words}); time.sleep(.2)
    check("types joined emoji, separate accents and other scripts exactly", tail(s).rstrip().endswith(f"field name={words}"))

    # Like Calculator, the keypad takes one character for each key press. No buttons are clicked for the sum itself.
    keypad = [name[0], round(name[1] + (402 - 83) * w / wide)]
    s = size(); act({"action": "left_click", "coordinate": keypad}, {"action": "type", "text": "17*23="}); time.sleep(.2)
    keys = re.findall(r"keypad key=.*all=(.*)", tail(s))
    check("types into a keypad, one key at a time", "keypad focus" in tail(s) and keys[-1:] == ["17*23="], f"got {keys[-1] if keys else None}")

    area = at["TextArea"]; long = "Line one\nLine two\twith a tab\n" + "The quick brown fox jumps over the lazy dog. " * 6
    s = size(); text, err, took = act({"action": "left_click", "coordinate": area}, {"action": "type", "text": long}); time.sleep(.3)
    got = tail(s).rstrip().split("text=")[-1].replace("⏎", "\n")
    check("types long text with line breaks exactly", got.rstrip() == long.rstrip(), f"{len(long)} characters in {took:.2f}s")

    # The pad is to the right of the text area.
    pad = [at["SecureTextField"][0] if "SecureTextField" in at else area[0] + round(360 * w / wide), area[1]]
    for action, want in [("right_click", "pad right"), ("middle_click", "pad middle"), ("double_click", "clicks=2"), ("triple_click", "clicks=3")]:
        s = size(); act({"action": action, "coordinate": pad}); time.sleep(.2); check(action, want in tail(s))
    s = size(); act({"action": "left_click", "coordinate": pad, "text": "shift"}); time.sleep(.2)
    check("shift-click", "mods=1" in tail(s))
    s = size(); act({"action": "left_click_drag", "start_coordinate": [pad[0] - 60, pad[1] - 30], "coordinate": [pad[0] + 60, pad[1] + 30]}); time.sleep(.2)
    m = re.search(r"pad up .*dragged=(\d+)", tail(s)); check("drag", bool(m) and int(m[1]) > 5, m[0] if m else "")
    s = size(); act({"action": "mouse_move", "coordinate": pad}, {"action": "left_mouse_down"}, {"action": "mouse_move", "coordinate": [pad[0] + 40, pad[1]]}, {"action": "left_mouse_up"}); time.sleep(.2)
    check("hold, move, release", "pad down" in tail(s) and "pad up" in tail(s))
    s = size(); act({"action": "scroll", "coordinate": [pad[0], at["Slider"][1] + 60], "scroll_direction": "down", "scroll_amount": 10}); time.sleep(.5)
    ys = re.findall(r"list y=(\d+)", tail(s)); check("scroll down", bool(ys) and int(ys[-1]) > 100, f"y={ys[-1] if ys else None}")
    s = size(); sx, sy = at["Slider"]; act({"action": "left_click", "coordinate": [sx + 80, sy]}); time.sleep(.2)
    check("slider", "slider" in tail(s))

    s = size(); focus = {"action": "left_click", "coordinate": at["Button:Focus password"]}
    text, err, _ = act({"action": "left_click", "coordinate": [pad[0], name[1]]}, {"action": "type", "text": "not a password"}); time.sleep(.2)
    check("leaves a password field alone", err and "password field" in text and "field password" not in tail(s), text.splitlines()[0][:90])
    text, err, _ = act(focus, {"action": "type", "text": "not a password"}); time.sleep(.2)
    check("refuses to type a password", "1. left_click: OK" in text and err and "password field" in text and "field password" not in tail(s), text.splitlines()[1][:90])
    while "password focus off" not in tail(s): time.sleep(.1)
    s = size(); act(focus); text, err, took = act({"action": "left_click", "coordinate": at["Button:Count"]}); time.sleep(.2)
    check("holds still while Esc can't reach it", err and "at a password field" in text and "focus off" in tail(s) and "button Count" not in tail(s), f"waited {took:.1f}s")
    s = size(); text, err, _ = act({"action": "left_click", "coordinate": at["Button:Count"]}); time.sleep(.2)
    check("goes on afterwards", not err and "button Count" in tail(s))

    s = size(); text, err, _ = act({"action": "left_click", "coordinate": [w + 50, 10]}, {"action": "left_click", "coordinate": at["Button:Count"]}); time.sleep(.2)
    check("a bad step skips the rest", err and "Not executed" in text and "button Count" not in tail(s))

    def hint(words): return {"action": "draw", "clear": True, "shapes": [{"kind": "label", "text": words, "at": [at["Button:Count"][0], at["Button:Count"][1] - 90]}]}
    s = size(); print("Press No.", flush=True)
    text, err, _ = act(hint("Answer NO in the panel"), {"action": "left_click", "coordinate": at["Button:Delete"]}); time.sleep(.2)
    check("No means it is not clicked", err and "said no" in text and "button Delete" not in tail(s), text.splitlines()[1])
    s = size(); print("Press Yes.", flush=True)
    text, err, _ = act(hint("Answer YES in the panel"), {"action": "left_click", "coordinate": at["Button:Send"]}); time.sleep(.2)
    check("Yes means it is", not err and "button Send" in tail(s))

    text, err, _ = act({"action": "draw", "shapes": [{"kind": "circle", "at": at["Button:Count"], "radius": 40}, {"kind": "arrow", "from": [at["Button:Count"][0] + 200, at["Button:Count"][1] + 200], "to": at["Button:Count"]},
                        {"kind": "label", "text": "This counts your clicks", "at": [at["Button:Count"][0] + 180, at["Button:Count"][1] + 205]}]})
    check("draws", not err)
    text, err, _ = act({"action": "zoom", "region": [name[0] - 100, name[1] - 40, name[0] + 100, name[1] + 40]}); check("zoom", not err)
    text, err, _ = act({"action": "draw", "clear": True}); check("clears drawings", not err)

    for kind, lands in [("through", True), ("solid", False), ("glass", False)]:
        c = cover(kind, *at["Button:Count"]); s = size()
        text, err, _ = act({"action": "left_click", "coordinate": at["Button:Count"]}); time.sleep(.2)
        c.stdin.close(); c.wait(); time.sleep(.3)
        check(f"a click under a {kind} overlay {'lands' if lands else 'is held back'}", ("button Count" in tail(s)) == lands and err != lands, text.splitlines()[0][:110])

    times, s = [], size()
    for _ in range(8):
        text, err, took = act({"action": "left_click", "coordinate": at["Button:Count"]}); times.append(took)
        if err: break
    time.sleep(.2); landed = tail(s).count("button Count")
    check("eight clicks in a row all land", landed == 8 and not err, f"{landed} landed" + (": " + text.splitlines()[0][:110] if err else ""))
    times.sort(); print(f"click + settled new picture: median {times[len(times)//2]:.2f}s, slowest {times[-1]:.2f}s")

    if "--by-hand" in sys.argv:
        # Taking over. Input from another program does not count here, so ask the app's log who sent it.
        app = str(root / "dist/Skydive Playground.app")
        def heard(since):
            time.sleep(1.5)
            r = subprocess.run(["/usr/bin/log", "show", "--start", since, "--style", "compact", "--predicate", 'subsystem == "dev.claudeskydive.app"'], capture_output=True, text=True)
            return [l.split("] ", 1)[-1] for l in r.stdout.splitlines() if "someone else's input" in l or "escape" in l]
        def now(): return time.strftime("%Y-%m-%d %H:%M:%S")
        t = now(); text, err, _ = act(hint("Hands off for 5 seconds"), {"action": "wait", "duration": 5}, {"action": "open", "target": app})
        check("hands off is left alone", not err, "; ".join(heard(t)))
        print("Move the real mouse for 10 seconds.", flush=True)
        t = now(); text, err, _ = act(hint("Move the real mouse for 10 seconds"), {"action": "wait", "duration": 10}, {"action": "open", "target": app})
        said = heard(t); check("a real mouse takes over", "person is using" in text and any("mouse, hardware" in l for l in said), "; ".join(said))
        print("Press Esc twice on the real keyboard.", flush=True)
        time.sleep(3); bring_forward()
        t = now(); text, err, _ = act(hint("Press Esc twice on the real keyboard"), {"action": "wait", "duration": 20}, {"action": "open", "target": app})
        said = heard(t); check("a real double Esc stops", "Stopped by the person" in text and any("twice, stopping, hardware" in l for l in said), "; ".join(said))
finally:
    relay.stdin.close(); time.sleep(.5); relay.terminate(); play.terminate()
    print(f"\n{len(passed)} passed, {len(failed)} failed" + (": " + ", ".join(failed) if failed else ""))
sys.exit(1 if failed else 0)
