<p align="center"><img src="assets/logo.png" width="128" alt="Claude Skydive logo"></p>
<h1 align="center">Claude Skydive</h1>

A Mac app that lets Claude use your screen beside you, live. Press a shortcut, say or type what you want, and watch
Claude move the real pointer, click and type in the app you have open. Grab the mouse and it steps aside.

**This is an unofficial, independent project. It is not made, endorsed or supported by Anthropic or OpenAI.**
"Claude" is Anthropic's name, and "Skydive" is the name of a feature in OpenAI's ChatGPT. The idea of working live in the
foreground comes from that feature. All code and artwork here are original.

<p align="center"><img src="docs/panel-working.png" width="520" alt="The panel while Claude is typing"></p>

## What it does

- **Works in front of you.** It uses your real pointer and keyboard in whatever app is open.
- **Starts early.** Each step runs as soon as Claude has written it, before the whole reply is finished.
- **Skips Claude when it can.** "Scroll down", "next tab", "press cmd+t" and "open Safari" run at once, with no model call.
- **Takes corrections.** Type or talk while it works, and it changes course.
- **Points things out.** It can draw arrows, circles and labels on your screen to explain something.
- **Shows without touching, if you want.** In Show mode it only draws and explains, and never clicks or types.
- **Listens, if you want.** Speech becomes text on your Mac. Only the text is sent.

## What you need

- A Mac with macOS 26 or later, and Xcode to build it (tested only on macOS 27 with Xcode 27)
- One of the three ways to connect Claude, below

## Build it

```bash
scripts/build-app.sh --install
```

```bash
open "/Applications/Claude Skydive.app"
```

It sits in your Applications folder with its own icon. Click the icon, or press the shortcut, to open the panel.

The app then walks you through its permissions.

<p align="center"><img src="docs/setup.png" width="380" alt="The Set Up window"></p>

| Switch in System Settings, Privacy & Security | Why |
|---|---|
| System & App Protection Override (called Accessibility before macOS 27.3) | To use the mouse and keyboard |
| Screen & System Audio Recording | To see the screen, only while it is in use |
| Input Monitoring | To notice you taking over, if macOS asks about each app separately |

Since macOS 27.3 you choose which apps Claude Skydive may use. Click ⓘ next to Claude Skydive in that list, add an app, and pick
"Ask First" (macOS asks you when Claude needs it) or ongoing access. For an app that isn't on the list, macOS refuses without
asking. The panel then shows a card that names the app and takes you to the right place, and Claude waits up to four minutes.

If you say no, stop Claude, or don't answer, the same requester isn't allowed to ask about that again: not on its next try, and
not after it reconnects. The panel lists what was turned down, with a "Let It Ask Again" button. A new request of your own
always starts fresh.

**Rebuilding.** macOS remembers permissions by signature. The build script signs with a certificate called "Claude Skydive
Local Signing" from your login keychain if there is one, or with `SIGN_IDENTITY="Developer ID Application: …"`. With neither,
macOS treats every build as a new app: if a switch is on but Set Up still says "Turn on", remove Claude Skydive from that list
with the − button and add it again.

`scripts/local-identity.sh` makes that certificate for you. It stays in your login keychain, no other Mac trusts it, and it
changes nothing else. Build again afterwards and give the permissions once more; from then on they stay. The first build
asks to use the new key: choose Always Allow.

## Check the setup

```bash
"/Applications/Claude Skydive.app/Contents/MacOS/Claude Skydive" --doctor
```

It lists each permission and the account, says what to turn on and where, and exits with 0 only when the app is ready. Add
`--json` for a script. macOS gives the permissions to the app, not to the Terminal you ask from, so the answer comes from the
open app. The app also keeps it in `~/Library/Application Support/ClaudeSkydive/readiness.json`. That file holds facts
such as "Screen Recording is on", never a key or anything seen, typed or said.

`--print-config` in place of `--doctor` prints the lines that connect Claude Code and Claude Desktop.

**Setting it up with a coding agent.** An agent such as Claude Code can clone, build and install this for you, and read
`--doctor` to see what is left. Only you can turn on the permissions, connect an account and allow connections: the agent
cannot do those for you, and should not try.

## Connect Claude

1. **With your Claude plan, through Claude Code or Claude Desktop.** Turn on Settings, Connect, and copy the line it shows.
   Claude Code or Claude Desktop then uses this app as a tool, within your plan's normal limits. You approve each connection.
2. **With a browser sign-in, no API key.** This uses a Claude Console account through Anthropic's own `ant` command line tool:
   `brew install anthropics/tap/ant`. Usage is billed to that account as API usage. Max and Ultra plans include monthly API
   credits, which you claim on claude.ai.
3. **With an API key.** It is kept in your Mac's Keychain.

The app can't sign in to claude.ai with your plan directly, because Anthropic doesn't allow other apps to do that.

## Use it

| | |
|---|---|
| Open the panel | ⌃⌥ Space (you can change it) |
| Stop | Esc twice, the Stop button, or say "stop" |
| Take over | Move the mouse or type. Claude skips its remaining steps and looks again |

Only one thing drives the Mac at a time. Your own request ends whatever Claude Code or Claude Desktop was doing there.

### Instant commands

These run on your Mac the moment you send them. Claude is not asked, so they need no account and cost nothing.

| Say or type | What happens |
|---|---|
| scroll down, scroll up a bit, scroll down a lot, scroll right 20, scroll to the top | Scrolls what is under the pointer |
| page down, next tab, previous tab, new tab, new window, zoom in, zoom out, actual size, reload, full screen | One key press |
| press cmd+t, press command shift t, press return, press the escape key | Exactly the keys you name |
| open Safari, open the Notes app, open github.com, open ~/Documents | Opens the app, web address, file or folder |
| clear the drawings | Removes what Claude drew |
| again, more, a little more | Repeats the one before, within a minute |

Only a whole request in one of these forms counts. "Scroll down until you see the total", "open the last email from Ana" and
everything else goes to Claude as before, and so does "open" for a name your Mac doesn't know. Nothing here types text,
closes a window, quits an app or undoes anything, apart from the keys you name after "press". Each one passes the same
checks as Claude's own steps: blocked apps, password fields, the question before a risky step, and you taking over. While
Claude is in the middle of something, the same words steer Claude instead. Settings, Control turns them off.

### Show mode

Turn on Show mode in Settings, Control, or in the menu bar menu, when you want to learn where something is and do it
yourself. Claude looks, draws on the screen and explains. Every click, key press, scroll, drag and "open" is refused on your
Mac, whoever asks: the panel, an instant command, Claude Code or Claude Desktop.

## Safety

Claude can make mistakes, and text on a page can try to mislead it. Stay at the screen while it works.

<p align="center"><img src="docs/panel-question.png" width="520" alt="The panel asking before it clicks Send"></p>

- It asks before steps that look risky, such as Send, Delete, Buy or running a command. It goes by the button's label, so
  it can miss one with an unusual name.
- In Show mode it does nothing but look, draw and ask. The refusal happens on your Mac, not in the model.
- It doesn't click password fields or type into them. While any password field has focus, macOS hides the keyboard from
  other apps, so Esc couldn't stop Claude. It does nothing until the field loses focus.
- It only acts while it can notice you. If macOS stops reporting your mouse and keyboard, or takes the permission away, it lets go
  of what it holds and stops. It then needs a new picture before it goes on.
- It can't see or touch password managers, Keychain Access, the Claude app or itself. You can block more apps.
- **Other programs can press its buttons.** If another tool on your Mac can control the mouse, it can also press Allow or Yes.

## Privacy

While it works, pictures of your screen and your words go to Claude: straight to Anthropic's API, or to the Claude app you
connected. Blocked apps are left out of the pictures. Nothing goes to the author of this project, and there is no tracking.
The app's log on your Mac notes events such as "Esc twice", never what is on screen, typed or said.

## How it compares with ChatGPT's Skydive

It aims for the same feel, but it isn't as fast. ChatGPT's Skydive streams live video and sound to its model. Claude works
from still pictures, one after each group of steps. In the practice window a click and a fresh picture took about 0.7
seconds, plus the time Claude needs to think.

## Tests

```bash
swift test --no-parallel
```

Four of the tests show small windows for a moment. Leave the mouse and keyboard alone while they run.

`scripts/build-app.sh --playground` also builds a harmless practice window, and `scripts/e2e.py <folder>` drives the real app
against it. Add `--by-hand` to check that a real mouse and a real Esc key stop it.

New in this version and tested only with a simulated Mac, not yet by hand in the real app: instant commands, Show mode,
`--doctor` and its readiness file. `scripts/local-identity.sh` was tried in a keychain made for the test, where two
different builds got the same signature; it has not been run on a login keychain.

Tried by hand with a signed-in account: a short Calculator sum, finding and playing a song in Spotify, pressing Stop partway through a
task, and taking over with the mouse. Tested only in simulation: use from Claude Code or Claude Desktop, and what happens when macOS
stops reporting your input. Not tested yet: longer tasks, the browser sign-in with the real `ant` tool, live microphone use, and access
to every app at once.

## Ideas from other projects

Instant commands, Show mode, the doctor check and the local signing certificate follow ideas from two other open-source
apps of this kind, [Freefall](https://github.com/walidboulanouar/freefall) and [DeskDive](https://github.com/lymvista/DeskDive). No code or artwork was taken from
either.

## Licence

[MIT](LICENSE)
