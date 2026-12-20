import AVFoundation
import CoreAudio
import Foundation
import SkydiveCore
import Speech

/// Reads speech with Apple's recogniser, on this Mac. Each call reads the whole stretch from the start, which takes
/// a few hundredths of a second and gives better text than reading along, because the end of the sentence is known.
public final class AppleReader: SpeechReader, @unchecked Sendable {
    private let lock = NSLock()
    private var locale: Locale
    private var format: AVAudioFormat?

    public init(locale: Locale = .current) { self.locale = locale }

    public func prepare() async throws {
        let (found, format) = try await Ears.prepare(lock.withLock { locale })
        lock.withLock { (locale, self.format) = (found, format) }
        _ = await read([Float](repeating: 0, count: Int(VoiceLine.rate / 2)))  // loads the model
    }

    public func read(_ samples: [Float]) async -> Reading {
        let (locale, format) = lock.withLock { (self.locale, self.format) }
        guard let format, let buffer = Self.buffer(samples, as: format) else { return Reading() }
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.transcriptionConfidence])
        let analyzer = SpeechAnalyzer(modules: [t], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        let (sound, input) = AsyncStream<AnalyzerInput>.makeStream()
        let words = Task { () -> Reading in
            var s = "", sum = 0.0, letters = 0
            do {
                for try await r in t.results where r.isFinal {
                    s += String(r.text.characters)
                    for run in r.text.runs {
                        guard let sure = run.transcriptionConfidence else { continue }
                        let n = r.text[run.range].characters.count
                        (sum, letters) = (sum + sure * Double(n), letters + n)
                    }
                }
            } catch {}
            return Reading(s.trimmingCharacters(in: .whitespacesAndNewlines), confidence: letters > 0 ? sum / Double(letters) : 1)
        }
        do {
            try await analyzer.start(inputSequence: sound)
            input.yield(AnalyzerInput(buffer: buffer))
            input.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            input.finish()
            await analyzer.cancelAndFinishNow()
        }
        return await words.value
    }

    static func buffer(_ samples: [Float], as format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let plain = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceLine.rate, channels: 1, interleaved: false),
              let b = AVAudioPCMBuffer(pcmFormat: plain, frameCapacity: AVAudioFrameCount(samples.count)), !samples.isEmpty else { return nil }
        b.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return Sound.convert(b, to: format)
    }
}

public enum Sound {
    /// The bytes of a sound file: 16-bit mono.
    public static func wav(_ samples: [Float], _ rate: Double) -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + samples.count * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(UInt32(samples.count * 2))
        for s in samples { put(Int16(max(-1, min(1, s)) * 32767)) }
        return d
    }

    /// One whole buffer into another format.
    static func convert(_ b: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if b.format == format { return b }
        guard let c = AVAudioConverter(from: b.format, to: format),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(b.frameLength) * format.sampleRate / b.format.sampleRate) + 64) else { return nil }
        var given = false
        c.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .endOfStream; return nil }
            given = true
            status.pointee = .haveData
            return b
        }
        return out
    }

    static func floats(_ b: AVAudioPCMBuffer) -> [Float] {
        let n = Int(b.frameLength)
        if let d = b.floatChannelData { return Array(UnsafeBufferPointer(start: d[0], count: n)) }
        if let d = b.int16ChannelData { return UnsafeBufferPointer(start: d[0], count: n).map { Float($0) / 32768 } }
        if let d = b.int32ChannelData { return UnsafeBufferPointer(start: d[0], count: n).map { Float($0) / 2_147_483_648 } }
        return []
    }

    static func resample(_ samples: [Float], from: Double, to: Double) -> [Float] {
        guard from != to, !samples.isEmpty, let a = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: from, channels: 1, interleaved: false),
              let z = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: to, channels: 1, interleaved: false),
              let b = AVAudioPCMBuffer(pcmFormat: a, frameCapacity: AVAudioFrameCount(samples.count)) else { return samples }
        b.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return convert(b, to: z).map(floats) ?? samples
    }
}

/// Claude's voice, made on this Mac by the system's speech synthesiser. The sound goes to the conversation's own
/// track and not straight to the loudspeaker, so it can be cut mid-word and taken out of what the microphone hears.
public final class AppleVoice: NSObject, SpeechMaker, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    public struct Choice: Sendable, Equatable, Identifiable {
        public var id: String, name: String
        /// 1 basic, 2 enhanced, 3 premium.
        public var quality: Int
    }

    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = [], rate = 22_050.0, bytesPerFrame = 4
        private var marks: [(byte: Int, utf16: Int)] = []
        private var done: CheckedContinuation<Void, Never>?
        private var isOver = false

        func wait() async { await withCheckedContinuation { c in if lock.withLock({ if isOver { return true }; done = c; return false }) { c.resume() } } }
        func finish() {
            let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { done = nil; isOver = true }; return done }
            c?.resume()
        }
        func take(_ buffer: AVAudioBuffer) {
            guard let b = buffer as? AVAudioPCMBuffer, b.frameLength > 1 else { return }
            let new = Sound.floats(b)
            lock.withLock {
                (rate, bytesPerFrame) = (b.format.sampleRate, Int(b.format.streamDescription.pointee.mBytesPerFrame))
                samples += new
            }
        }
        func mark(_ m: [AVSpeechSynthesisMarker]) {
            lock.withLock { marks += m.filter { $0.mark == .word }.map { (Int($0.byteSampleOffset), $0.textRange.location) } }
        }
        func clip(_ text: String, at wanted: Double) -> SpeechTrack.Clip? {
            let (samples, rate, bytes, marks) = lock.withLock { (self.samples, self.rate, max(1, bytesPerFrame), self.marks) }
            guard !samples.isEmpty else { return nil }
            // The synthesiser starts with a short silence, which would only make Claude slower to answer.
            let lead = min(samples.firstIndex { abs($0) > 0.003 } ?? 0, samples.count - 1)
            let sound = Sound.resample(Array(samples[lead...]), from: rate, to: wanted)
            let units = Array(text.utf16)
            var m = marks.map { SpeechTrack.Mark(sample: max(0, Int(Double($0.byte / bytes - lead) * wanted / rate)),
                                                 characters: String(decoding: units.prefix($0.utf16), as: UTF16.self).count) }
            m.append(.init(sample: sound.count, characters: text.count))
            return SpeechTrack.Clip(text: text, samples: sound, marks: m.sorted { $0.sample < $1.sample })
        }
    }

    private let lock = NSLock()
    private var voiceID: String?
    private var pace: Float = AVSpeechUtteranceDefaultSpeechRate
    private var jobs: [ObjectIdentifier: Job] = [:]
    @MainActor private var synth: AVSpeechSynthesizer?

    public init(voice: String? = nil, pace: Float? = nil) {
        super.init()
        choose(voice: voice, pace: pace)
    }

    /// nil picks the best voice installed for the person's language.
    public func choose(voice: String?, pace: Float? = nil) {
        lock.withLock { voiceID = voice; if let pace { self.pace = pace } }
    }

    /// The voices worth offering: the person's language, best first, without the joke voices.
    public static func choices(for locale: Locale = .current) -> [Choice] {
        let language = locale.language.languageCode?.identifier ?? "en", region = locale.region?.identifier ?? ""
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(language) && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.identifier.contains("eloquence") }
            .sorted { a, b in
                if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
                let (x, y) = (a.language.hasSuffix(region), b.language.hasSuffix(region))
                return x != y ? x : a.name < b.name
            }
            .map { Choice(id: $0.identifier, name: $0.name + ($0.language.hasSuffix(region) ? "" : " (\($0.language))"), quality: $0.quality.rawValue) }
    }

    static func voice(_ id: String?, _ locale: Locale = .current) -> AVSpeechSynthesisVoice? {
        if let id, let v = AVSpeechSynthesisVoice(identifier: id) { return v }
        let all = choices(for: locale), usual = AVSpeechSynthesisVoice(language: locale.identifier(.bcp47))
        if let usual, all.first.map({ $0.quality <= usual.quality.rawValue }) ?? true { return usual }
        return all.first.flatMap { AVSpeechSynthesisVoice(identifier: $0.id) } ?? usual ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    public func prepare() async throws { _ = await make("Okay.", rate: VoiceLine.voiceRate) }  // the first sentence is slow otherwise

    public func speak(_ text: String, rate: Double) -> AsyncStream<SpeechTrack.Clip> {
        AsyncStream { out in
            let t = Task {
                if let clip = await make(text, rate: rate) { out.yield(clip) }
                out.finish()
            }
            out.onTermination = { _ in t.cancel() }
        }
    }

    public func make(_ text: String, rate: Double) async -> SpeechTrack.Clip? {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let (id, pace) = lock.withLock { (voiceID, self.pace) }
        let job = Job()
        await write(text, id, pace, job)
        return job.clip(text, at: rate)
    }

    @MainActor private func write(_ text: String, _ id: String?, _ pace: Float, _ job: Job) async {
        let synth = self.synth ?? AVSpeechSynthesizer()
        if self.synth == nil { synth.delegate = self; self.synth = synth }
        let u = AVSpeechUtterance(string: text)
        (u.voice, u.rate) = (Self.voice(id), pace)
        let key = ObjectIdentifier(u)
        lock.withLock { jobs[key] = job }
        let giveUp = Task { try? await Task.sleep(for: .seconds(8)); job.finish() }  // a voice that was removed can stay silent for ever
        synth.write(u, toBufferCallback: { job.take($0) }, toMarkerCallback: { job.mark($0) })
        await job.wait()
        giveUp.cancel()
        lock.withLock { jobs[key] = nil }
    }

    private func over(_ u: AVSpeechUtterance) { lock.withLock { jobs[ObjectIdentifier(u)] }?.finish() }
    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { over(u) }
    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { over(u) }
}

/// Claude's voice: ElevenLabs' if the person has set that up, and the Mac's own whenever it doesn't answer.
public final class ClaudeVoice: SpeechMaker, @unchecked Sendable {
    /// What the person chose at ElevenLabs.
    public struct Cloud: Sendable, Equatable {
        public var key: String, voice: String, pace: Double
        public init(key: String, voice: String, pace: Double) { self.key = key; self.voice = voice; self.pace = pace }
    }

    public let mac = AppleVoice()
    private let lock = NSLock()
    private var cloud: Cloud?, service: ElevenLabs?
    private var model = 0
    /// After a failure the Mac's voice takes over at once, instead of making the person wait for another one.
    private var restsUntil: ContinuousClock.Instant?
    private var told: ElevenLabs.Problem?
    private let connect: @Sendable (String) -> ElevenLabs
    /// Called once for each new reason why the Mac's voice has to step in.
    public var onProblem: (@Sendable (ElevenLabs.Problem) -> Void)?

    public init(connect: @escaping @Sendable (String) -> ElevenLabs = { ElevenLabs(key: $0) }) { self.connect = connect }

    public func choose(_ new: Cloud?) {
        lock.withLock {
            guard new != cloud else { return }
            if new?.key != cloud?.key { service = new.map { connect($0.key) } }
            (cloud, model, restsUntil, told) = (new, 0, nil, nil)
        }
    }

    private var ready: (ElevenLabs, Cloud, String)? {
        lock.withLock {
            guard let service, let cloud, restsUntil.map({ $0 < .now }) ?? true else { return nil }
            return (service, cloud, ElevenLabs.models[model])
        }
    }

    public func prepare() async throws {
        try await mac.prepare()
        if let (service, _, _) = ready { Task { _ = try? await service.voices() } }  // opens the connection, so the first sentence is quicker
    }

    public func speak(_ text: String, rate: Double) -> AsyncStream<SpeechTrack.Clip> {
        AsyncStream { out in
            let t = Task {
                var rest = text
                while !rest.isEmpty, let (service, cloud, model) = ready, rate == ElevenLabs.rate {
                    do {
                        for try await clip in service.say(rest, voice: cloud.voice, model: model, pace: cloud.pace) {
                            rest = String(rest.dropFirst(clip.text.count).drop { $0.isWhitespace })
                            out.yield(clip)
                        }
                        rest = ""
                    } catch let p as ElevenLabs.Problem { failed(p, model) } catch { return out.finish() }
                }
                // The Mac's own voice says whatever is left.
                if !Task.isCancelled, let clip = await mac.make(rest, rate: rate) { out.yield(clip) }
                out.finish()
            }
            out.onTermination = { _ in t.cancel() }
        }
    }

    private func failed(_ p: ElevenLabs.Problem, _ used: String) {
        let isNew = lock.withLock { () -> Bool in
            if p == .model, ElevenLabs.models[model] == used, model + 1 < ElevenLabs.models.count { model += 1; return false }
            restsUntil = .now + (p.isLasting ? .seconds(86_400) : .seconds(60))
            defer { told = p }
            return told != p
        }
        if isNew { onProblem?(p) }
    }
}

/// The Mac's microphone and loudspeaker, with the system's echo cancelling between them: what Claude says is taken
/// out of what the microphone hears, so the person can talk over it without headphones.
public final class LiveSound: SoundDevice, @unchecked Sendable {
    private let lock = NSLock()
    private let work = DispatchQueue(label: "dev.claudeskydive.sound")
    private var engine: AVAudioEngine?
    private var watcher: (any NSObjectProtocol)?
    private var track: SpeechTrack?
    private var hear: (@Sendable ([Float]) -> Void)?
    private var lost: (@Sendable (String) -> Void)?
    private var rebuilds = 0
    /// False when the system's echo cancelling could not be used with these devices. Talking over Claude then works less well.
    public var cancelsEcho: Bool { lock.withLock { echoCancelled } }
    private var echoCancelled = true

    public init() {}

    public func start(playing track: SpeechTrack, hear: @escaping @Sendable ([Float]) -> Void, lost: @escaping @Sendable (String) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw ActionError.failed("Turn on Microphone for Claude Skydive in System Settings, under Privacy & Security, to talk to it.")
        }
        lock.withLock { (self.track, self.hear, self.lost) = (track, hear, lost) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            work.async { c.resume(with: Result { try self.build() }) }
        }
        let w = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] n in
            // Never rebuild inside the notification: the engine may still be holding its own lock.
            self?.work.asyncAfter(deadline: .now() + 0.3) { self?.changed(n.object as? AVAudioEngine) }
        }
        lock.withLock { watcher = w }
    }

    public func stop() {
        let (e, w) = lock.withLock { () -> (AVAudioEngine?, (any NSObjectProtocol)?) in
            defer { (engine, watcher, track, hear, lost) = (nil, nil, nil, nil, nil) }
            return (engine, watcher)
        }
        if let w { NotificationCenter.default.removeObserver(w) }
        guard let e else { return }
        work.async { Self.close(e) }
    }

    private static func close(_ e: AVAudioEngine) {
        e.inputNode.removeTap(onBus: 0)
        e.stop()
    }

    /// With echo cancelling if these devices allow it, and without if not. AirPods' microphone with the Mac's own speakers is one pair that doesn't.
    private func build() throws {
        do { try build(cancellingEcho: true) } catch { try build(cancellingEcho: false) }
    }

    private func build(cancellingEcho: Bool) throws {
        guard let track = lock.withLock({ self.track }) else { return }
        let e = AVAudioEngine()
        let voice = AVAudioFormat(standardFormatWithSampleRate: track.rate, channels: 1)!
        let source = AVAudioSourceNode(format: voice) { _, _, frames, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            track.render(into: UnsafeMutableBufferPointer(start: first, count: Int(frames)))
            for b in buffers.dropFirst() { b.mData?.copyMemory(from: first, byteCount: Int(frames) * MemoryLayout<Float>.size) }
            return noErr
        }
        e.attach(source)
        e.connect(source, to: e.mainMixerNode, format: voice)
        if cancellingEcho {
            try e.inputNode.setVoiceProcessingEnabled(true)
            e.inputNode.isVoiceProcessingAGCEnabled = false  // it would turn up what is left of Claude's voice in every pause
            // Music and video from other apps stay nearly as loud as they were.
            e.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: true, duckingLevel: .min)
        }
        let mic = e.inputNode.outputFormat(forBus: 0)
        guard mic.sampleRate > 0, mic.channelCount > 0,
              let one = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: mic.sampleRate, channels: 1, interleaved: false),
              let wanted = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceLine.rate, channels: 1, interleaved: false),
              let convert = AVAudioConverter(from: one, to: wanted) else { throw ActionError.failed("No microphone was found.") }
        // With echo cancelling the microphone arrives as five or nine channels. Only the first is the cleaned voice,
        // and mixing them down gives silence.
        e.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard let self, let d = buffer.floatChannelData, buffer.frameLength > 0,
                  let mono = AVAudioPCMBuffer(pcmFormat: one, frameCapacity: buffer.frameLength),
                  let out = AVAudioPCMBuffer(pcmFormat: wanted, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * VoiceLine.rate / mic.sampleRate) + 32) else { return }
            mono.frameLength = buffer.frameLength
            mono.floatChannelData![0].update(from: d[0], count: Int(buffer.frameLength))
            var given = false
            convert.convert(to: out, error: nil) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return mono
            }
            if out.frameLength > 0 { self.lock.withLock { self.hear }?(Sound.floats(out)) }
        }
        e.prepare()
        do { try e.start() } catch {
            e.inputNode.removeTap(onBus: 0)
            throw ActionError.failed("Couldn’t start the microphone and speakers: \(error.localizedDescription)")
        }
        lock.withLock { (engine, echoCancelled) = (e, cancellingEcho) }
    }

    /// Headphones were plugged in, or the microphone changed. The engine has stopped itself and has to be set up again.
    private func changed(_ which: AVAudioEngine?) {
        guard let old = lock.withLock({ engine }), which === old, !old.isRunning else { return }
        Self.close(old)
        lock.withLock { engine = nil; rebuilds += 1 }
        do { try build() } catch {
            let tell = lock.withLock { lost }
            stop()
            tell?("The microphone or speakers changed, and voice mode couldn’t carry on with the new ones.")
        }
    }
}

/// Sound from other apps. A video could say "go ahead", so a spoken yes is not taken while anything else is playing.
public enum OtherSound {
    public static func isPlaying() -> Bool {
        func read<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
            var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return false }
        return ids.contains { id in
            var pid: pid_t = 0, running: UInt32 = 0
            return read(id, kAudioProcessPropertyPID, &pid) && pid != getpid() && read(id, kAudioProcessPropertyIsRunningOutput, &running) && running != 0
        }
    }
}
