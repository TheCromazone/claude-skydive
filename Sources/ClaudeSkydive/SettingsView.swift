import AppKit
import SkydiveCore
import SkydiveMac
import SwiftUI
import UniformTypeIdentifiers

/// Asks Claude's API whether a key works. Listing models costs nothing.
enum KeyCheck {
    static func run(_ key: String) async -> String? {
        var r = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!, timeoutInterval: 15)
        r.setValue(key, forHTTPHeaderField: "x-api-key")
        r.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        do {
            let (_, response) = try await URLSession(configuration: .ephemeral).data(for: r)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: return nil
            case 401, 403: return "Claude didn’t accept this key."
            case let code: return "Couldn’t check the key (error \(code)). Try again."
            }
        } catch { return "Couldn’t reach Claude to check the key." }
    }
}

/// Signing in, or adding a key, for the panel's own conversations.
struct AccountView: View {
    let model: AppModel
    @State private var problem: ConsoleSignIn.Problem?
    @State private var message = ""
    @State private var usesKey = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.account {
            case .console:
                HStack {
                    Label("Signed in to Claude Console", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Sign out") { Task { message = await model.signOut() ? "" : "Couldn’t sign out. Try again." } }
                }
            case .key:
                HStack {
                    Label("API key saved in your keychain", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Remove") { KeyStore.claude.remove(); model.refreshAccount() }
                }
            case .none: choices
            }
            if !message.isEmpty { note(message).foregroundStyle(.red) }
        }
    }

    @ViewBuilder private var choices: some View {
        if model.isSigningIn {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Approve the sign-in in your browser")
                Spacer()
                Button("Cancel") { model.cancelSignIn() }
            }
        } else {
            Button("Sign in with your browser", action: signIn).buttonStyle(.borderedProminent).tint(.violet)
        }
        if problem == .toolMissing {
            note("This needs Anthropic’s sign-in tool. Run this in Terminal once, then try again:")
            HStack {
                Text(ConsoleSignIn.installCommand).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ConsoleSignIn.installCommand, forType: .string)
                    copied = true
                }
            }
        }
        note("No API key needed. Max and Ultra plans include API credits each month. [Claim them on claude.ai](https://claude.ai/settings/billing), then sign in to the Console account you linked.")
            .foregroundStyle(.secondary)
        if usesKey { KeyField(model: model) }
        else { Button("Use an API key instead") { usesKey = true }.buttonStyle(.link).font(.callout) }
    }

    private func note(_ t: LocalizedStringKey) -> some View { Text(t).font(.callout).fixedSize(horizontal: false, vertical: true) }
    private func note(_ t: String) -> some View { note(LocalizedStringKey(t)) }

    private func signIn() {
        (problem, message, copied) = (nil, "", false)
        Task {
            problem = await model.signIn()
            if problem == .notFinished { message = "The sign-in didn’t finish. Try again." }
        }
    }
}

struct KeyField: View {
    let model: AppModel
    @State private var key = ""
    @State private var message = ""
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SecureField("API key", text: $key, prompt: Text("sk-ant-…")).labelsHidden().textFieldStyle(.roundedBorder).onSubmit(save)
                Button(checking ? "Checking…" : "Save", action: save).disabled(key.isEmpty || checking)
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.red) }
            HStack(spacing: 4) {
                Text("Use of the API is billed to your Claude Console account.").foregroundStyle(.secondary)
                Link("Get a key", destination: URL(string: "https://platform.claude.com/settings/keys")!)
            }
            .font(.callout)
        }
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !checking else { return }
        checking = true
        message = ""
        Task {
            if let problem = await KeyCheck.run(k) { message = problem }
            else if KeyStore.claude.save(k) { key = ""; model.refreshAccount() }
            else { message = "Couldn’t save the key in your keychain." }
            checking = false
        }
    }
}

/// The person's own ElevenLabs key, and which of that account's voices Claude has.
struct CloudVoice: View {
    @Bindable var model: AppModel
    @State private var key = ""
    @State private var message = ""
    @State private var checking = false

    var body: some View {
        if model.hasVoiceKey {
            Picker("Claude’s voice", selection: $model.prefs.cloudVoice) {
                ForEach(model.cloudVoices) { Text($0.name).tag(ElevenLabs.Voice?.some($0)) }
            }
            .task { await model.loadVoices() }
            LabeledContent { Button("Remove") { model.removeVoiceKey() } } label: {
                Label("ElevenLabs key saved in your keychain", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SecureField("ElevenLabs key", text: $key, prompt: Text("ElevenLabs API key")).labelsHidden().textFieldStyle(.roundedBorder).onSubmit(save)
                    Button(checking ? "Checking…" : "Save", action: save).disabled(key.isEmpty || checking)
                }
                if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.red) }
                HStack(spacing: 4) {
                    Text("It needs access to Text to Speech and Voices.").foregroundStyle(.secondary)
                    Link("Get a key", destination: URL(string: "https://elevenlabs.io/app/settings/api-keys")!)
                }
                .font(.callout)
            }
        }
        Text("What Claude says aloud is sent to ElevenLabs, kept in your history there, and counted towards your plan.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func save() {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !checking else { return }
        (checking, message) = (true, "")
        Task {
            message = await model.addVoiceKey(k) ?? ""
            if message.isEmpty { key = "" }
            checking = false
        }
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var copied = ""
    @State private var tab = 0

    init(model: AppModel, tab: Int = 0) { self.model = model; _tab = State(initialValue: tab) }

    private static let tabs = ["Claude", "Control", "Voice", "Connect"]

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $tab) { ForEach(0..<4, id: \.self) { Text(Self.tabs[$0]).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().controlSize(.large)
                .padding(.horizontal, 20).padding(.top, 14)
            switch tab {
            case 0: claude
            case 1: control
            case 2: voice
            default: connect
            }
        }
        .frame(width: 560, height: 540)
    }

    private var claude: some View {
        Form {
            Section("Account") { AccountView(model: model) }
            Section {
                Picker("Model", selection: $model.prefs.model) {
                    ForEach(ClaudeModel.allCases) { m in Text("\(m.name): \(m.blurb.prefix(1).lowercased() + m.blurb.dropFirst())").tag(m) }
                }
                Picker("Thinking", selection: $model.prefs.effort) { ForEach(Effort.allCases) { Text($0.name).tag($0) } }.pickerStyle(.segmented)
                Toggle(isOn: $model.prefs.fastMode) {
                    Text("Fast mode")
                    Text(model.prefs.model.hasFastMode ? "Same model, quicker replies, about twice the price." : "Available with Opus 5.5 and Fable 5.2.")
                }
                .disabled(!model.prefs.model.hasFastMode)
                Toggle(isOn: $model.prefs.sharpPictures) {
                    Text("Sharper pictures")
                    Text("Helps with tiny text. Slower, and uses more tokens.")
                }
            }
            Section("Standing instructions") {
                TextEditor(text: $model.prefs.instructions).font(.body).frame(height: 70).scrollContentBackground(.hidden)
                    .accessibilityLabel("Standing instructions")
            }
            if model.usage.input + model.usage.output > 0 {
                let u = model.usage
                Section { LabeledContent("This conversation", value: "\((u.input + u.cacheRead + u.cacheWrite).formatted()) tokens in, \(u.output.formatted()) out") }
            }
        }
        .formStyle(.grouped)
    }

    private var control: some View {
        Form {
            Section {
                Picker("Shortcut", selection: $model.prefs.shortcut) { ForEach(Shortcut.allCases) { Text($0.name).tag($0) } }
                if model.shortcutTaken { Text("Another app is using this shortcut. Pick a different one.").font(.callout).foregroundStyle(.red) }
                Picker("Pointer speed", selection: $model.prefs.speed) { ForEach(PointerSpeed.allCases) { Text($0.name).tag($0) } }.pickerStyle(.segmented)
            }
            Section {
                Toggle(isOn: $model.prefs.asksFirst) {
                    Text("Ask before risky steps")
                    Text("Sending, deleting, buying, running commands and similar. With this off, Claude goes ahead on its own judgement.")
                }
                Toggle(isOn: $model.prefs.showOnly) {
                    Text("Show mode")
                    Text("Claude draws on the screen and explains, and never clicks, types, scrolls or opens anything. Claude Code and Claude Desktop are held to it too.")
                }
            }
            Section {
                Toggle(isOn: $model.prefs.instantCommands) {
                    Text("Instant commands")
                    Text("“Scroll down”, “next tab”, “press cmd+t”, “open Safari” and the like run at once, without waiting for Claude. They pass the same checks.")
                }
            }
            Section {
                ForEach(model.prefs.extraBlockedApps.sorted { $0.value < $1.value }, id: \.key) { id, name in
                    HStack {
                        Text(name)
                        Spacer()
                        Button { model.prefs.extraBlockedApps[id] = nil } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain).accessibilityLabel("Unblock \(name)")
                    }
                }
                Button("Block an app…", action: pickApp)
            } header: { Text("Blocked apps") } footer: {
                Text("Claude can’t see or touch these. Password managers, Keychain Access and the Claude app are always blocked.")
            }
        }
        .formStyle(.grouped)
    }

    private var voice: some View {
        Form {
            Section {
                Toggle(isOn: $model.prefs.listensOnOpen) {
                    Text("Listen as soon as I open it")
                    Text("Speech is turned into text on this Mac. Only the text is sent to Claude.")
                }
                Toggle("Read replies aloud", isOn: $model.prefs.speaksReplies)
            } header: { Text("Dictation") } footer: { Text("The microphone button. Each sentence you say is sent as a request. Say “stop” to stop.") }
            Section {
                Picker("Voice made by", selection: $model.prefs.voiceFrom) { ForEach(VoiceSource.allCases) { Text($0.name).tag($0) } }
                if model.prefs.voiceFrom == .elevenLabs { CloudVoice(model: model) } else {
                    Picker("Claude’s voice", selection: $model.prefs.voiceID) {
                        Text("Best available").tag(String?.none)
                        ForEach(AppleVoice.choices()) { v in
                            Text(v.name + (v.quality == 3 ? " · Premium" : v.quality == 2 ? " · Enhanced" : "")).tag(String?.some(v.id))
                        }
                    }
                }
                Picker("Speaking speed", selection: $model.prefs.voicePace) { ForEach(VoicePace.allCases) { Text($0.name).tag($0) } }
                LabeledContent(model.voiceProblem ?? "") { Button("Hear It") { model.tryVoice() } }
                Toggle("Start voice mode when I open it", isOn: $model.prefs.talksOnOpen)
            } header: { Text("Voice mode") } footer: {
                Text("The waveform button, or ⌘T. Claude listens and talks at the same time: talk over it to change the plan, and say “stop”, “hold on”, “be quiet” or “goodbye”. "
                    + "Your voice is turned into text on this Mac. Only the text is sent to Claude. "
                    + (model.prefs.voiceFrom == .elevenLabs
                        ? "If ElevenLabs doesn’t answer, the Mac’s own voice takes over."
                        : "Claude’s voice is made on this Mac. For a more natural one, choose ElevenLabs above, or search for “System Voice” in System Settings, choose Manage Voices, and download a Premium one."))
            }
        }
        .formStyle(.grouped)
    }

    static var relayPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/skydive-mcp").path }
    static var codeCommand: String { "claude mcp add --scope user claude-skydive -- \"\(relayPath)\"" }
    static var desktopConfig: String { "{\n  \"mcpServers\": {\n    \"claude-skydive\": { \"command\": \"\(relayPath)\" }\n  }\n}" }

    private var connect: some View {
        Form {
            Section {
                Toggle(isOn: $model.prefs.allowsMCP) {
                    Text("Let Claude Desktop and Claude Code connect")
                    Text("They use your Claude plan’s normal limits: no API key, no API credits. You approve each connection.")
                }
                if model.guests > 0 { LabeledContent("Connected now", value: "\(model.guests)") }
            }
            if model.prefs.allowsMCP {
                Section("Claude Code: run this once in Terminal") { snippet(Self.codeCommand, "code") }
                Section("Claude Desktop: add this to claude_desktop_config.json, then reopen it") { snippet(Self.desktopConfig, "desktop") }
            }
        }
        .formStyle(.grouped)
    }

    private func snippet(_ text: String, _ id: String) -> some View {
        HStack(alignment: .top) {
            Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(copied == id ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = id
            }
        }
    }

    private func pickApp() {
        let p = NSOpenPanel()
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.application]
        p.prompt = "Block"
        guard p.runModal() == .OK, let u = p.url, let id = Bundle(url: u)?.bundleIdentifier else { return }
        model.prefs.extraBlockedApps[id] = u.deletingPathExtension().lastPathComponent
    }
}

struct SetupView: View {
    @Bindable var model: AppModel
    var done: () -> Void = {}
    /// Fixed values for pictures; nil reads the real permissions.
    var fixed: [Permission: Bool]?
    @State private var granted: [Permission: Bool] = [:]
    @State private var asked: Set<Permission> = []

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(nsImage: Logo.iconImage(256, margin: true)).resizable().frame(width: 104, height: 104).accessibilityHidden(true)
                Text("Claude Skydive").font(.system(size: 26, weight: .bold))
                Text("Claude sees your screen, moves your pointer and works beside you, live.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            VStack(spacing: 10) {
                row(.accessibility, "cursorarrow.click.2", SafetyPolicy.controlPane, "To use the mouse and keyboard")
                row(.screen, "rectangle.dashed.badge.record", "Screen Recording", "To see what you see, only while it’s in use")
                if granted[.accessibility] == true, fixed == nil, granted[.input] != true || !AppAccess.coversEveryApp {
                    row(.input, "hand.raised", "Input Monitoring", "To notice when you take over or press Esc twice")
                }
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: "person.crop.circle.badge.checkmark").font(.system(size: 18)).frame(width: 26).foregroundStyle(Color.violet).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Claude account").fontWeight(.semibold)
                        AccountView(model: model)
                        if !model.hasAccount {
                            Text("Or let Claude Code or Claude Desktop fly it on your plan’s normal limits: Settings, Connect.").font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(14)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
            }
            Text("While it works, pictures of your screen go to Claude. Press Esc twice to stop it.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button { done() } label: { Text("Start").frame(width: 140) }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(.violet)
                .disabled(!Permission.allCases.allSatisfy { granted[$0] ?? (fixed != nil) })
        }
        .padding(28)
        .frame(width: 500)
        .task {
            while !Task.isCancelled {
                for p in Permission.allCases { granted[p] = fixed?[p] ?? p.isGranted }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func row(_ p: Permission, _ icon: String, _ title: String, _ why: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 18)).frame(width: 26).foregroundStyle(Color.violet)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                Text(why).font(.callout).foregroundStyle(.secondary)
                if asked.contains(p), granted[p] != true {
                    // macOS ties a permission to the exact build, and its switch can stay on for an older one.
                    Text("Already on in System Settings? Select Claude Skydive there, remove it with the − button, then press Turn on again.")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if granted[p] == true { Label(p == .accessibility && fixed == nil && !AppAccess.coversEveryApp ? "Asks per app" : "On", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            else { Button("Turn on…") { asked.insert(p); p.request(); NSWorkspace.shared.open(p.settingsURL) }.accessibilityLabel("Turn on \(title)") }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
    }
}
