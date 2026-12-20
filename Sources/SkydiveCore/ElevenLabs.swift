import Foundation

/// ElevenLabs, a paid service whose voices sound like people. It gets the words Claude says aloud and sends back sound.
/// https://elevenlabs.io/docs/api-reference/text-to-speech/stream-with-timestamps
public struct ElevenLabs: Sendable {
    public struct Voice: Sendable, Hashable, Identifiable, Codable {
        public var id: String, name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    public enum Problem: Error, Equatable {
        case key, allowance, busy, unreachable, model, other(String)

        public var message: String {
            switch self {
            case .key: return "ElevenLabs didn’t accept the key."
            case .allowance: return "Your ElevenLabs account has no characters left."
            case .busy: return "ElevenLabs is busy."
            case .unreachable: return "Couldn’t reach ElevenLabs."
            case .model: return "Your ElevenLabs account can’t use this voice model."
            case .other(let m): return "ElevenLabs: \(m)"
            }
        }
        /// Trying again a minute later would not help.
        public var isLasting: Bool { self == .key || self == .allowance || self == .model }

        static func read(_ status: Int, _ body: Data) -> Problem {
            let detail = (try? JSONValue.parse(body))?["detail"]
            let code = (detail?["status"]?.string ?? detail?["code"]?.string ?? "").lowercased()
            let text = detail?["message"]?.string ?? detail?.string ?? "error \(status)"
            if code.contains("quota") || code.contains("credit") { return .allowance }  // comes as a 401 too
            if code.contains("permission") { return .other("this key has no access to Text to Speech or Voices.") }
            if code.contains("model") { return .model }
            if status == 401 { return .key }
            return status == 429 || status >= 500 ? .busy : .other(text)
        }
    }

    /// The quickest of their natural models first, then one that every account has.
    public static let models = ["eleven_v4_turbo", "eleven_flash_v2_5"]
    /// Sound arrives at this many samples a second. Higher rates need a dearer plan.
    public static let rate = 24_000.0

    private let key: String, server: URL, session: URLSession

    public init(key: String, server: URL = URL(string: "https://api.elevenlabs.io")!, session: URLSession? = nil) {
        self.key = key; self.server = server
        self.session = session ?? URLSession(configuration: .ephemeral)  // nothing Claude says is kept on disk
    }

    private func request(_ path: String, _ query: [URLQueryItem]) -> URLRequest {
        var r = URLRequest(url: server.appending(path: path).appending(queryItems: query))
        r.setValue(key, forHTTPHeaderField: "xi-api-key")
        r.timeoutInterval = 15
        return r
    }

    /// The voices in the person's account. Costs nothing, so it also serves to check the key.
    public func voices() async throws -> [Voice] {
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request("v2/voices", [.init(name: "page_size", value: "100")])) }
        catch { throw Problem.unreachable }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Problem.read(code, data) }
        return ((try? JSONValue.parse(data))?["voices"]?.array ?? []).compactMap { v in
            v["voice_id"]?.string.map { Voice(id: $0, name: v["name"]?.string ?? $0) }
        }
    }

    /// Says `text`, in clips of whole words that come as soon as they are made. `pace` is 1 for the voice's usual speed.
    public func say(_ text: String, voice: String, model: String, pace: Double = 1) -> AsyncThrowingStream<SpeechTrack.Clip, any Error> {
        var r = request("v1/text-to-speech/\(voice)/stream/with-timestamps", [.init(name: "output_format", value: "pcm_24000")])
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.timeoutInterval = 3  // without a byte. By then the Mac's own voice is the better answer
        var body: JSONValue = ["text": .string(text), "model_id": .string(model)]
        if pace != 1 { body["voice_settings"] = ["speed": .double(pace)] }
        r.httpBody = try? body.encoded()
        let request = r, session = self.session
        return AsyncThrowingStream { out in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard code == 200 else {
                        var data = Data()
                        for try await b in bytes { data.append(b); if data.count > 16_000 { break } }
                        throw Problem.read(code, data)
                    }
                    var cutter = WordCutter(text: text, rate: Self.rate)
                    for try await line in bytes.lines {
                        let json = line.hasPrefix("data:") ? String(line.dropFirst(5)) : line
                        guard let chunk = try? JSONValue.parse(json) else { continue }
                        if let clip = cutter.add(chunk) { out.yield(clip) }
                    }
                    if let clip = cutter.finish() { out.yield(clip) }
                    out.finish()
                } catch let p as Problem { out.finish(throwing: p)
                } catch { out.finish(throwing: Task.isCancelled ? CancellationError() : Problem.unreachable) }
            }
            out.onTermination = { _ in task.cancel() }
        }
    }
}

/// Cuts speech that is still arriving between words, so that playing can start at once and it is always known what was heard.
struct WordCutter {
    private let text: String, rate: Double
    /// Sound not handed out yet, and where it begins.
    private var waiting: [Float] = [], begins = 0
    private var odd: UInt8?
    private var started = false, lead = 0
    /// The characters timed so far, and where each ends.
    private var timed: [Character] = [], ends: [Int] = []
    private var handedOut = 0

    init(text: String, rate: Double) { self.text = text; self.rate = rate }

    private var arrived: Int { begins + waiting.count }

    mutating func add(_ chunk: JSONValue) -> SpeechTrack.Clip? {
        let before = arrived
        if let sound = chunk["audio_base64"]?.string.flatMap({ Data(base64Encoded: $0) }) { take(sound) }
        if let a = chunk["alignment"], let letters = a["characters"]?.array, let from = a["character_start_times_seconds"]?.array,
           let to = a["character_end_times_seconds"]?.array, letters.count == to.count, letters.count == from.count {
            // The times count from the start of the sound, or of this chunk: the documentation doesn't say. Time never runs backwards.
            let first = Int((from.first?.number ?? 0) * rate), isOwn = first < (ends.last ?? 0) - Int(0.05 * rate)
            for (c, t) in zip(letters, to) {
                for letter in c.string ?? "" {
                    timed.append(letter)
                    ends.append(max(ends.last ?? 0, (isOwn ? before : 0) + Int((t.number ?? 0) * rate)))
                }
            }
        }
        // Up to the last word whose sound is all here.
        guard let cut = timed.indices.last(where: { $0 > handedOut && timed[$0].isWhitespace && ends[$0 - 1] <= arrived && ends[$0 - 1] > begins }) else { return nil }
        return clip(to: cut, sample: ends[cut - 1])
    }

    /// What is left once everything has arrived.
    mutating func finish() -> SpeechTrack.Clip? {
        guard !waiting.isEmpty else { return nil }
        guard !timed.isEmpty else { return .init(text: text, samples: waiting) }  // without times, the track goes by length
        // If the last words came without times, they still belong to the end.
        let known = String(timed)
        if text.hasPrefix(known) {
            let rest = text.dropFirst(known.count)
            timed += rest
            ends += [Int](repeating: arrived, count: rest.count)
        }
        var c = clip(to: timed.count, sample: arrived)
        c.goesOn = false
        return c.text.isEmpty ? nil : c
    }

    private mutating func clip(to end: Int, sample: Int) -> SpeechTrack.Clip {
        let words = timed[handedOut..<end], n = min(max(0, sample - begins), waiting.count)
        let blank = words.prefix { $0.isWhitespace }.count
        var marks: [SpeechTrack.Mark] = []
        for i in handedOut + blank..<max(end, handedOut + blank) where i + 1 == end || timed[i + 1].isWhitespace {
            guard !timed[i].isWhitespace else { continue }
            marks.append(.init(sample: min(n, max(0, ends[i] - begins)), characters: i + 1 - handedOut - blank))
        }
        let c = SpeechTrack.Clip(text: String(words.dropFirst(blank)), samples: Array(waiting[..<n]), marks: marks, goesOn: true)
        waiting.removeFirst(n)
        (begins, handedOut) = (begins + n, end)
        return c
    }

    /// 16-bit samples, lowest byte first. A chunk may end in the middle of one.
    private mutating func take(_ data: Data) {
        var bytes = [UInt8](data)
        if let odd { bytes.insert(odd, at: 0) }
        odd = bytes.count % 2 == 1 ? bytes.removeLast() : nil
        var new = stride(from: 0, to: bytes.count, by: 2).map { Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32768 }
        if !started {
            // The silence before the first word would only make Claude slower to answer.
            let quiet = new.firstIndex { abs($0) > 0.003 } ?? new.count
            started = quiet < new.count
            begins += quiet
            new.removeFirst(quiet)
        }
        waiting += new
    }
}
