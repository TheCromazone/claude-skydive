import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveMac

/// ElevenLabs' side, as its documentation describes it. Each character takes a twentieth of a second.
private enum Made {
    static let each = 0.05
    static let perCharacter = Int(each * ElevenLabs.rate)

    /// One line of the answer: sound for some characters, and when each is said.
    static func line(_ text: String, from start: Int, timesFrom zero: Int? = 0, loudness: Int16 = 9000) -> String {
        let n = text.count
        var bytes = [UInt8]()
        for _ in 0..<n * perCharacter { bytes += [UInt8(truncatingIfNeeded: loudness), UInt8(truncatingIfNeeded: loudness >> 8)] }
        var o: JSONValue = ["audio_base64": .string(Data(bytes).base64EncodedString())]
        if let zero {
            o["alignment"] = ["characters": .array(text.map { .string(String($0)) }),
                              "character_start_times_seconds": .array((0..<n).map { .double(Double(start - zero + $0) * each) }),
                              "character_end_times_seconds": .array((0..<n).map { .double(Double(start - zero + $0 + 1) * each) })]
        }
        return String(decoding: try! o.encoded(), as: UTF8.self) + "\n"
    }
    static let head = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nconnection: close\r\n\r\n"
    static func no(_ status: Int, _ code: String) -> String {
        let body = #"{"detail":{"status":"\#(code)","message":"No."}}"#
        return "HTTP/1.1 \(status) No\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n" + body
    }
    static func service(_ s: LocalHTTP) -> ElevenLabs { ElevenLabs(key: "xi-test", server: URL(string: "http://127.0.0.1:\(s.port)")!) }
}

@Suite struct WordCutting {
    private func cut(_ text: String, _ pieces: [(String, Int, Int?)]) -> [SpeechTrack.Clip] {
        var c = WordCutter(text: text, rate: ElevenLabs.rate)
        return pieces.compactMap { c.add(try! JSONValue.parse(Made.line($0.0, from: $0.1, timesFrom: $0.2))) } + [c.finish()].compactMap { $0 }
    }

    @Test func clipsEndBetweenWordsWhicheverWayTimesAreCounted() {
        let text = "Sure, opening Spotify now."
        for zeros in [[0, 0, 0], [0, 9, 17]] {  // from the start of the sound, and from the start of each chunk
            let clips = cut(text, [("Sure, ope", 0, zeros[0]), ("ning Spo", 9, zeros[1]), ("tify now.", 17, zeros[2])])
            #expect(clips.map(\.text) == ["Sure,", "opening", "Spotify", "now."])
            #expect(clips.map(\.goesOn) == [true, true, true, false])
            #expect(clips.reduce(0) { $0 + $1.samples.count } == text.count * Made.perCharacter)
            #expect(clips[0].samples.count == 5 * Made.perCharacter)
            #expect(clips[2].marks == [.init(sample: 7 * Made.perCharacter + Made.perCharacter, characters: 7)])  // with the space before it
        }
    }
    @Test func withoutTimesItIsOneClip() {
        let clips = cut("Hi there.", [("Hi t", 0, nil), ("here.", 4, nil)])
        #expect(clips.map(\.text) == ["Hi there."] && clips[0].marks.isEmpty && clips[0].samples.count == 9 * Made.perCharacter && !clips[0].goesOn)
    }
    @Test func lastWordsWithoutTimesAreKept() {
        let clips = cut("All done now.", [("All do", 0, 0), ("ne now.", 6, nil)])
        #expect(clips.map(\.text).joined(separator: " ") == "All done now.")
        #expect(clips.reduce(0) { $0 + $1.samples.count } == 13 * Made.perCharacter)
    }
    @Test func aSampleSplitBetweenChunksAndTheFirstSilenceAreHandled() {
        var c = WordCutter(text: "Hi", rate: ElevenLabs.rate)
        var sound = [UInt8](repeating: 0, count: 2 * 480)  // a silence first
        for _ in 0..<2400 { sound += [0x28, 0x23] }  // 9000
        func chunk(_ b: ArraySlice<UInt8>) -> JSONValue { ["audio_base64": .string(Data(b).base64EncodedString())] }
        _ = c.add(chunk(sound[..<1001]))
        _ = c.add(chunk(sound[1001...]))
        let s = c.finish()?.samples ?? []
        #expect(s.count == 2400 && s.allSatisfy { abs($0 - 9000 / 32768) < 0.0001 })
    }
    @Test func piecesOfASentencePlayWithoutAGap() {
        let t = SpeechTrack(rate: 1000)
        t.add(.init(text: "Sure,", samples: [Float](repeating: 0.5, count: 100), goesOn: true))
        t.add(.init(text: "opening", samples: [Float](repeating: 0.5, count: 100)))
        #expect(abs(t.secondsLeft - 0.2 - SpeechTrack.breath) < 0.001)
        var out = [Float](repeating: 0, count: 150)
        out.withUnsafeMutableBufferPointer { t.render(into: $0) }
        #expect(t.said.hasPrefix("Sure,") && out[99] > 0.2 && out[101] > 0.2)
    }
}

@Suite struct NaturalVoice {
    private final class Problems: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [ElevenLabs.Problem] = []
        var all: [ElevenLabs.Problem] { lock.withLock { _all } }
        func add(_ p: ElevenLabs.Problem) { lock.withLock { _all.append(p) } }
    }
    private func voice(_ s: LocalHTTP, _ problems: Problems = .init(), pace: Double = 1) -> ClaudeVoice {
        let v = ClaudeVoice { _ in Made.service(s) }
        v.choose(.init(key: "xi-test", voice: "v1", pace: pace))
        v.onProblem = { problems.add($0) }
        return v
    }
    private func said(_ v: ClaudeVoice, _ text: String) async -> [SpeechTrack.Clip] {
        var all: [SpeechTrack.Clip] = []
        for await c in v.speak(text, rate: VoiceLine.voiceRate) { all.append(c) }
        return all
    }

    @Test func theFirstWordsComeBeforeTheRestIsMade() async throws {
        let s = LocalHTTP([[(Made.head + Made.line("Sure, ope", from: 0), 0), (Made.line("ning it.", from: 9), 0.5)]])
        let began = ContinuousClock.now
        var first: Double?, all: [String] = []
        for await c in voice(s, pace: 1.12).speak("Sure, opening it.", rate: VoiceLine.voiceRate) {
            if first == nil { first = (ContinuousClock.now - began).seconds }
            all.append(c.text)
        }
        #expect(all.joined(separator: " ") == "Sure, opening it." && (first ?? 9) < 0.4)
        let r = s.requests[0]
        #expect(r.hasPrefix("POST /v1/text-to-speech/v1/stream/with-timestamps?output_format=pcm_24000 ") && r.lowercased().contains("xi-api-key: xi-test\r\n"))
        #expect(r.contains(#""model_id":"eleven_v4_turbo""#) && r.contains(#""speed":1.12"#) && r.contains(#""text":"Sure, opening it.""#))
    }
    @Test func theMacTakesOverWhenTheAccountIsEmptyAndSaysWhyOnce() async {
        let s = LocalHTTP([[(Made.no(401, "quota_exceeded"), 0)]]), p = Problems(), v = voice(s, p)
        #expect(await said(v, "Hello there.").map(\.text) == ["Hello there."])
        #expect(await said(v, "And again.").map(\.text) == ["And again."])
        #expect(p.all == [.allowance] && s.requests.count == 1)  // the second sentence did not wait for another no
    }
    @Test func theMacSaysTheRestWhenTheConnectionBreaks() async {
        let cut = "HTTP/1.1 200 OK\r\ncontent-length: 9999999\r\nconnection: close\r\n\r\n" + Made.line("Sure, ope", from: 0)
        let s = LocalHTTP([[(cut, 0)]]), p = Problems()
        let clips = await said(voice(s, p), "Sure, opening it now.")
        #expect(clips.map(\.text) == ["Sure,", "opening it now."] && p.all == [.unreachable])
    }
    @Test func anAccountWithoutTheNewestModelGetsTheOther() async {
        let s = LocalHTTP([[(Made.no(400, "model_not_allowed"), 0)], [(Made.head + Made.line("Hi.", from: 0), 0)], [(Made.head + Made.line("Yes.", from: 0), 0)]])
        let p = Problems(), v = voice(s, p)
        #expect(await said(v, "Hi.").map(\.text) == ["Hi."])
        #expect(await said(v, "Yes.").map(\.text) == ["Yes."])
        #expect(s.requests.map { $0.contains("eleven_flash_v2_5") } == [false, true, true] && p.all.isEmpty)
    }
    @Test func listsVoicesAndExplainsARefusedKey() async throws {
        let body = #"{"voices":[{"voice_id":"a","name":"Ann"},{"voice_id":"b"}],"has_more":false}"#
        let s = LocalHTTP([[("HTTP/1.1 200 OK\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n" + body, 0)], [(Made.no(401, "invalid_api_key"), 0)]])
        #expect(try await Made.service(s).voices() == [.init(id: "a", name: "Ann"), .init(id: "b", name: "b")])
        await #expect(throws: ElevenLabs.Problem.key) { try await Made.service(s).voices() }
    }
    @Test(arguments: [(401, "quota_exceeded", ElevenLabs.Problem.allowance), (401, "missing_permissions", .other("this key has no access to Text to Speech or Voices.")),
                      (402, "payment_required", .other("No.")), (429, "too_many_concurrent_requests", .busy), (503, "", .busy), (422, "model_not_found", .model)])
    func everyRefusalHasAPlainReason(_ status: Int, _ code: String, _ wanted: ElevenLabs.Problem) {
        #expect(ElevenLabs.Problem.read(status, Data(#"{"detail":{"status":"\#(code)","message":"No."}}"#.utf8)) == wanted && !wanted.message.isEmpty)
    }
    @Test func nothingIsSentUnlessItWasSetUp() async {
        let v = ClaudeVoice { _ in Issue.record("ElevenLabs was asked"); return ElevenLabs(key: "") }
        #expect(await said(v, "Hello.").map(\.text) == ["Hello."])
    }
}
