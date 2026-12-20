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
- **Talks with you.** In voice mode you talk and Claude answers aloud while it works. Talk over it to change the plan.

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
| Voice mode | ⌘T in the panel, or the waveform button |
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

## Voice mode

Press ⌘T in the panel and just talk. Claude answers aloud, says what it is doing between steps, and keeps listening while it
talks and works.

| Say | What happens |
|---|---|
| Anything, while it talks or works | It lowers its voice at your first sound and falls silent once it hears words. It starts no new step while you talk, then follows what you said: "no, use Notes instead of the browser" |
| "Mm-hmm", "okay" while it talks or works | It carries on |
| "Stop" | It stops working and talking |
| "Hold on" | It stops and waits for you |
| "Be quiet" | It stops talking and keeps working |
| "Goodbye" | Voice mode ends. So does ⌘T, the ✕ button, or ten quiet minutes |

- **A spoken yes has to be clear.** Claude reads its question aloud. "Go ahead", "do it" or "send it" counts as yes; a bare
  "yes" doesn't, and neither does anything while a video or music is playing on the Mac, or anything that could be Claude's
  own voice coming back through the microphone. The buttons always work.
- **It waits for you to finish.** A sentence that trails off on "and…" gets two seconds; a finished one gets half a second.
- **It doesn't act on a mumble.** One to three words that the Mac's speech recogniser isn't sure of are never taken as a
  request, because a hum or a cough reads the same way. The panel says "Didn't catch that" and you say it again. "Stop",
  "hold on" and "be quiet" always count.
- **You can still type**, and Claude answers a typed message aloud.
- **Instant commands work by voice too.** Say "scroll down" and it happens without asking Claude; the app says what it did.
- **Use headphones if it keeps interrupting itself.** With the Mac's own speakers it relies on macOS echo cancelling. Where
  that isn't available, the panel says so and Claude listens only when it isn't talking.

### Claude's voice

Claude's API takes text and pictures, not sound, and the voices of the Claude and ChatGPT apps aren't offered to other apps.
So this app turns your speech into text on your Mac and has Claude's answer read out. Claude never hears your tone of voice.
Choose who reads in Settings, Voice:

- **This Mac** (the default): free, and nothing is sent anywhere. A Premium system voice sounds far better than the basic one.
- **ElevenLabs**: close to a real person. It needs your own account there. Create a key with access to Text to Speech and
  Voices, paste it in Settings, and pick one of your account's voices. The key is kept in your keychain. What Claude says
  counts towards your plan. If ElevenLabs is slow, unreachable or out of characters, the Mac's voice carries on mid-sentence.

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

In a long conversation, from very roughly twenty pictures on, the app asks Anthropic's API to hold it, pictures included, between
requests. Then each request only has to send what is new. Anthropic says it holds this encrypted and in memory only, and deletes it
within an hour of the last use: [data retention for message threads](https://platform.claude.com/docs/en/build-with-claude/message-threads#data-retention).
That comes on top of how Anthropic treats any API request. Where an account can't use it, everything is sent each time, as before.

The sound of your voice never leaves your Mac. In voice mode and dictation the microphone is turned into text on the Mac, and
only that text is sent. Nothing you say is recorded or saved, and the microphone is off whenever voice mode and dictation are.

If you choose ElevenLabs for Claude's voice, the words Claude says aloud are sent to ElevenLabs, and so is anything from your
screen that it reads out or mentions. ElevenLabs keeps them in your account's history under its own privacy policy. Your words
and the pictures are not sent there.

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

`ClaudeSkydive --converse <folder>` rehearses voice mode: recorded voices talk to the app through a simulated microphone and
loudspeaker, with the real speech recogniser and voice, a scripted Claude and a pretend Mac. It checks 28 things, such as how
soon a turn ends, being talked over, nods, its own echo, "stop", and spoken approvals, and writes the results and a sound
recording of every scene to the folder.

In real use, voice mode writes one line to the system log each time Claude starts to answer: how long you waited for its first
sound, in seconds, and nothing of what was said. Every reply from Claude adds another: whether all messages or only the new
ones were sent, and when its first words came. Each step adds its kind and how long it took. To read the last ten minutes:

```bash
/usr/bin/log show --last 10m --predicate 'subsystem == "dev.claudeskydive.app" AND (eventMessage CONTAINS "first sound" OR category == "claude")'
```

`ClaudeSkydive --time-claude <folder> --pay` measures how long Claude takes to start answering in three ways: sending
everything, letting the API hold the conversation, and with Sonnet. It costs about $1 on the signed-in account, sends drawn
pictures and not your screen, and does nothing without `--pay`.

New in this version and tested only with a simulated Mac, not yet by hand in the real app: instant commands, Show mode,
`--doctor` and its readiness file. `scripts/local-identity.sh` was tried in a keychain made for the test, where two
different builds got the same signature; it has not been run on a login keychain.

Tried by hand with a signed-in account: a short Calculator sum, finding and playing a song in Spotify, pressing Stop partway through a
task, and taking over with the mouse. Tested only in simulation: use from Claude Code or Claude Desktop, what happens when macOS
stops reporting your input. Not tested yet: longer tasks, the browser sign-in with the real `ant` tool, and access to every app at once.

Voice mode was rehearsed as above and then used once for about ten minutes with a real microphone and a signed-in account. In
those 21 answers Claude's first sound came 3.2 seconds after the last word at the median, and between 1.6 and 8.6. That is
slower than the 2 seconds it aims for. The waits grew with the conversation, because every request sent all the pictures again.

A second, shorter try let the API hold the conversation from the start. The requests became small, but Claude took about 2
seconds to begin each answer, where requests of that size had taken about 0.8 before. Whether that comes from holding the
conversation or from a slow evening isn't known; `--time-claude` is there to find out. Until then only long conversations are held.
In the same try the app waited the full 0.9 seconds for the screen to settle after every step, mostly for something small that
kept moving, and steps seemed to include fixed two-second waits. Both are shortened now, which has been tested in simulation only.
So has the ElevenLabs voice: against a stand-in that follows its documentation, never with a real account.

Not checked one by one in real use: other microphones and loudspeakers, changing them
during a conversation, and every phrase in the table above. That was before instant commands and Show mode joined the same
build; together they have only been rehearsed.

## Ideas from other projects

Instant commands, Show mode, the doctor check and the local signing certificate follow ideas from two other open-source
apps of this kind, [Freefall](https://github.com/walidboulanouar/freefall) and [DeskDive](https://github.com/lymvista/DeskDive). No code or artwork was taken from
either.

## Licence

[MIT](LICENSE)
