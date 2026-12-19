import AVFoundation
import Foundation
import SkydiveCore
import Speech

/// Turns speech into requests, on this Mac. Audio never leaves it; only the words are sent to Claude.
///
/// Claude has no live audio input, so this listens for the natural end of a sentence and hands over the
/// text. The person can keep talking while Claude works: each new sentence steers it.
public final class Ears: @unchecked Sendable {
    public enum Event: Sendable, Equatable {
        case ready
        case level(Float)
        case hearing(String)
        case heard(String)
        case failed(String)
    }

    /// One sentence. Its recogniser finishes on its own time while the next sentence is already being heard.
    private final class Utterance: @unchecked Sendable {
        let input: AsyncStream<AnalyzerInput>.Continuation
        let analyzer: SpeechAnalyzer
        var reader: Task<String, Never>?
        init(_ input: AsyncStream<AnalyzerInput>.Continuation, _ analyzer: SpeechAnalyzer) { self.input = input; self.analyzer = analyzer }
    }

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var current: Utterance?
    private var ends = Endpointer()
    private var muted = false
    private var turning = false
    private var open = false
    private var locale: Locale
    private let emit: @Sendable (Event) -> Void

    public init(locale: Locale = .current, emit: @escaping @Sendable (Event) -> Void) { self.locale = locale; self.emit = emit }

    public var isListening: Bool { lock.withLock { engine != nil } }

    /// While Claude is talking, so it does not hear itself.
    public func mute(_ on: Bool) { lock.withLock { muted = on } }

    private static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }

    /// Downloads Apple's speech model for the language if this Mac does not have it yet.
    public static func prepare(_ locale: Locale) async throws -> (Locale, AVAudioFormat) {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw ActionError.failed("This Mac can’t transcribe your language yet. You can still type.")
        }
        let t = makeTranscriber(supported)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await request.downloadAndInstall() }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else {
            throw ActionError.failed("Speech recognition isn’t available on this Mac. You can still type.")
        }
        return (supported, format)
    }

    public func start() async {
        guard !isListening else { return }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            return emit(.failed("Turn on Microphone for Claude Skydive in System Settings to talk to it."))
        }
        do {
            let (found, format) = try await Self.prepare(locale)
            lock.withLock { locale = found }
            try await beginUtterance()
            let audio = AVAudioEngine()
            let mic = audio.inputNode.outputFormat(forBus: 0)
            guard mic.sampleRate > 0, let convert = AVAudioConverter(from: mic, to: format) else {
                throw ActionError.failed("No microphone was found.")
            }
            audio.inputNode.installTap(onBus: 0, bufferSize: 1024, format: mic) { [weak self] buffer, _ in
                self?.take(buffer, convert, format)
            }
            audio.prepare()
            try audio.start()
            lock.withLock { engine = audio; open = true }
            emit(.ready)
        } catch {
            stop()
            emit(.failed((error as? ActionError)?.message ?? "Couldn’t start listening: \(error.localizedDescription)"))
        }
    }

    public func stop() {
        let (audio, u) = lock.withLock { () -> (AVAudioEngine?, Utterance?) in
            defer { engine = nil; current = nil; ends = Endpointer(); turning = false; open = false }
            return (engine, current)
        }
        audio?.inputNode.removeTap(onBus: 0)
        audio?.stop()
        if let u { u.input.finish(); Task { await u.analyzer.cancelAndFinishNow() } }
    }

    /// Runs an audio file through the same path as the microphone. Used for testing.
    public func transcribe(file: URL) async throws {
        let (found, format) = try await Self.prepare(locale)
        lock.withLock { locale = found }
        lock.withLock { open = true }
        try await beginUtterance()
        let audio = try AVAudioFile(forReading: file)
        guard let convert = AVAudioConverter(from: audio.processingFormat, to: format) else { throw ActionError.failed("Unreadable audio.") }
        while audio.framePosition < audio.length, let b = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 2048) {
            do { try audio.read(into: b) } catch { break }
            if b.frameLength == 0 { break }
            take(b, convert, format)
            try await Task.sleep(for: .seconds(Double(b.frameLength) / b.format.sampleRate))
        }
        // Silence, as a microphone would keep sending.
        for _ in 0..<60 {
            guard let b = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 2048) else { break }
            b.frameLength = 2048
            take(b, convert, format)
            try await Task.sleep(for: .seconds(2048 / b.format.sampleRate))
        }
    }

    private func take(_ buffer: AVAudioPCMBuffer, _ convert: AVAudioConverter, _ format: AVAudioFormat) {
        var sum: Float = 0
        if let d = buffer.floatChannelData?[0] { for i in 0..<Int(buffer.frameLength) { sum += d[i] * d[i] } }
        let level = buffer.frameLength > 0 ? (sum / Float(buffer.frameLength)).squareRoot() : 0
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var given = false
        convert.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        let (target, ended) = lock.withLock { () -> (Utterance?, Bool) in
            if muted { return (nil, false) }
            let over = ends.hear(level, for: seconds)
            defer { if over { turning = true } }
            return (current, over && !turning)
        }
        guard let target else { return }
        if out.frameLength > 0 { target.input.yield(AnalyzerInput(buffer: out)) }
        emit(.level(level))
        if ended { Task { await self.turnOver(target) } }
    }

    /// Starts the next sentence, then lets the last one finish and hands it over.
    private func turnOver(_ old: Utterance) async {
        try? await beginUtterance()
        let stillOpen = lock.withLock { turning = false; return open }
        guard stillOpen else { return stop() }  // the microphone was switched off in between
        old.input.finish()
        try? await old.analyzer.finalizeAndFinishThroughEndOfInput()
        let text = await old.reader?.value ?? ""
        emit(.hearing(""))
        if !text.isEmpty { emit(.heard(text)) }
    }

    private func beginUtterance() async throws {
        let t = Self.makeTranscriber(lock.withLock { locale })
        let analyzer = SpeechAnalyzer(modules: [t], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        let (seq, input) = AsyncStream<AnalyzerInput>.makeStream()
        let u = Utterance(input, analyzer)
        u.reader = Task { [weak self, weak u] in
            var settled = "", latest = ""
            do {
                for try await r in t.results {
                    let words = String(r.text.characters)
                    if r.isFinal { settled += words }
                    latest = (r.isFinal ? settled : settled + words).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let self, let u else { break }
                    let isCurrent = self.lock.withLock { () -> Bool in
                        guard self.current === u else { return false }
                        if !latest.isEmpty { self.ends.words() }
                        return true
                    }
                    if isCurrent { self.emit(.hearing(latest)) }
                }
            } catch {}
            return latest
        }
        try await analyzer.start(inputSequence: seq)
        lock.withLock { current = u }
    }
}

/// Reads Claude's replies aloud, if the person wants that.
@MainActor public final class Voice: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    public var onSpeaking: ((Bool) -> Void)?

    public override init() { super.init(); synth.delegate = self }

    /// With no voice given, it sounds the way the person set up their Mac to speak.
    public func say(_ text: String, voice: String? = nil, pace: Float? = nil) {
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: text)
        if voice != nil || pace != nil { (u.voice, u.rate) = (AppleVoice.voice(voice), pace ?? AVSpeechUtteranceDefaultSpeechRate) }
        else { u.prefersAssistiveTechnologySettings = true }
        onSpeaking?(true)
        synth.speak(u)
    }
    public func hush() { synth.stopSpeaking(at: .immediate); onSpeaking?(false) }

    nonisolated public func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.onSpeaking?(false) }
    }
}
