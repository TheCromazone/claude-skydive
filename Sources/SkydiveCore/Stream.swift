import Foundation

/// Splits a Server-Sent Events byte stream into `data:` payloads.
public struct SSEParser: Sendable {
    private var data: [String] = []
    public init() {}

    /// Feed one line without its line ending. Returns a payload when an event completes.
    public mutating func line(_ line: String) -> String? {
        if line.isEmpty {
            defer { data.removeAll(keepingCapacity: true) }
            return data.isEmpty ? nil : data.joined(separator: "\n")
        }
        if line.hasPrefix("data:") {
            var v = line.dropFirst(5)
            if v.first == " " { v = v.dropFirst() }
            data.append(String(v))
        }
        return nil
    }
}

/// Reads the value of one string field out of JSON that is still arriving, so text can be typed
/// while Claude is still writing it.
public struct StreamingStringField: Sendable {
    private let key: String
    private var raw: [UInt8] = []
    private var consumed = 0
    private var started = false
    public private(set) var finished = false

    public init(key: String) { self.key = key }

    public mutating func append(_ fragment: String) -> String {
        raw.append(contentsOf: fragment.utf8)
        guard !finished else { return "" }
        if !started {
            guard let start = findValueStart() else { return "" }
            consumed = start
            started = true
        }
        return drain()
    }

    /// Finds `"key" : "` at the top level of the object and returns the index after the opening quote.
    private func findValueStart() -> Int? {
        var i = 0, depth = 0
        var lastString: String?
        var afterColon = false
        while i < raw.count {
            let c = raw[i]
            switch c {
            case UInt8(ascii: "\""):
                if afterColon, depth == 1, lastString == key { return i + 1 }
                var j = i + 1
                while j < raw.count, raw[j] != UInt8(ascii: "\"") { j += raw[j] == UInt8(ascii: "\\") ? 2 : 1 }
                guard j < raw.count else { return nil }
                if !afterColon { lastString = String(decoding: raw[(i + 1)..<j], as: UTF8.self) }
                i = j
            case UInt8(ascii: ":"): afterColon = true
            case UInt8(ascii: ","): afterColon = false
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; afterColon = false
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1; afterColon = false
            default: break
            }
            i += 1
        }
        return nil
    }

    private mutating func drain() -> String {
        var end = consumed
        while end < raw.count {
            let c = raw[end]
            if c == UInt8(ascii: "\"") { finished = true; break }
            if c == UInt8(ascii: "\\") {
                guard end + 1 < raw.count else { break }
                if raw[end + 1] == UInt8(ascii: "u") {
                    guard end + 6 <= raw.count else { break }
                    let hex = String(decoding: raw[(end + 2)..<(end + 6)], as: UTF8.self)
                    if let unit = UInt16(hex, radix: 16), (0xD800..<0xDC00).contains(unit) {
                        guard end + 12 <= raw.count else { break }  // wait for the other half of the pair
                        end += 12
                    } else { end += 6 }
                } else { end += 2 }
                continue
            }
            let width = c < 0x80 ? 1 : c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : 2
            guard end + width <= raw.count else { break }
            end += width
        }
        guard end > consumed else { return "" }
        let slice = [UInt8(ascii: "\"")] + raw[consumed..<end] + [UInt8(ascii: "\"")]
        consumed = end
        return (try? JSONValue.parse(Data(slice)))?.string ?? ""
    }
}

public struct ToolCall: Sendable, Equatable {
    public var id: String
    public var name: String
    public var toolset: String?
    /// nil when the arguments did not arrive as valid JSON.
    public var input: JSONValue?

    public init(id: String, name: String, toolset: String? = nil, input: JSONValue?) {
        self.id = id; self.name = name; self.toolset = toolset; self.input = input
    }
}

public struct TokenUsage: Sendable, Equatable {
    public var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
    public init() {}
    public static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        var r = a
        r.input += b.input; r.output += b.output; r.cacheRead += b.cacheRead; r.cacheWrite += b.cacheWrite
        return r
    }
}

/// Rebuilds one assistant message from stream events and reports each useful piece the moment it is ready.
public struct MessageAssembler: Sendable {
    public enum Output: Sendable, Equatable {
        case text(String)
        /// A short note between steps, saying what Claude found and does next.
        case note(String)
        /// Words ended here, and what follows is something else.
        case pause
        case typing(id: String, String)
        case call(ToolCall)
    }

    private struct Open: Sendable { var block: JSONValue; var json = ""; var field: StreamingStringField? }
    /// What the API puts in place of a note it could not finish.
    static let cutShort = "This part of the response was interrupted before it finished."
    private var open: [Int: Open] = [:]
    private var done: [(Int, JSONValue)] = []
    public private(set) var stopReason: String?
    public private(set) var refusalCategory: String?
    public private(set) var usage = TokenUsage()
    public private(set) var id: String?
    /// The reply arrived to its very end.
    public private(set) var isComplete = false
    /// Another model answered, because a safety check stopped the chosen one.
    public private(set) var isFromFallback = false

    public init() {}

    public mutating func apply(_ event: JSONValue) throws -> [Output] {
        switch event["type"]?.string {
        case "message_start":
            id = event["message"]?["id"]?.string
            readUsage(event["message"]?["usage"])
        case "content_block_start":
            guard let i = event["index"]?.integer, let block = event["content_block"] else { return [] }
            var o = Open(block: block)
            if block["type"]?.string == "tool_use", block["name"]?.string == "type", block["toolset_name"] != nil {
                o.field = StreamingStringField(key: "text")
            }
            open[i] = o
            if let t = block["text"]?.string, !t.isEmpty { return [.text(t)] }
        case "content_block_delta":
            guard let i = event["index"]?.integer, let delta = event["delta"], open[i] != nil else { return [] }
            switch delta["type"]?.string {
            case "text_delta":
                let t = delta["text"]?.string ?? ""
                open[i]!.block["text"] = .string((open[i]!.block["text"]?.string ?? "") + t)
                return t.isEmpty ? [] : [.text(t)]
            case "input_json_delta":
                let part = delta["partial_json"]?.string ?? ""
                open[i]!.json += part
                if let typed = open[i]!.field?.append(part), !typed.isEmpty, let id = open[i]!.block["id"]?.string {
                    return [.typing(id: id, typed)]
                }
            case "thinking_delta":
                let t = delta["thinking"]?.string ?? ""
                open[i]!.block["thinking"] = .string((open[i]!.block["thinking"]?.string ?? "") + t)
                // Reasoning always arrives empty, so anything readable here was written for the person.
                return t.isEmpty || t == Self.cutShort ? [] : [.note(t)]
            case "signature_delta":
                open[i]!.block["signature"] = .string((open[i]!.block["signature"]?.string ?? "") + (delta["signature"]?.string ?? ""))
            default: break
            }
        case "content_block_stop":
            guard let i = event["index"]?.integer, var o = open.removeValue(forKey: i) else { return [] }
            guard o.block["type"]?.string == "tool_use" else {
                done.append((i, o.block))
                let words = o.block["text"]?.string ?? o.block["thinking"]?.string ?? ""
                return words.isEmpty || words == Self.cutShort ? [] : [.pause]
            }
            let input: JSONValue?
            if o.json.isEmpty { input = o.block["input"] ?? .object([:]) }
            else {
                let parsed = try? JSONValue.parse(o.json)
                input = parsed?.object == nil ? nil : parsed
            }
            o.block["input"] = input ?? .object([:])
            done.append((i, o.block))
            return [.call(ToolCall(id: o.block["id"]?.string ?? "", name: o.block["name"]?.string ?? "",
                                   toolset: o.block["toolset_name"]?.string, input: input))]
        case "message_delta":
            if let r = event["delta"]?["stop_reason"]?.string { stopReason = r }
            refusalCategory = event["delta"]?["stop_details"]?["category"]?.string ?? refusalCategory
            readUsage(event["usage"])
            if event["usage"]?["iterations"]?.array?.contains(where: { $0["type"]?.string == "fallback_message" }) == true { isFromFallback = true }
        case "message_stop": isComplete = true
        case "error":
            throw ModelError.api(status: 0, type: event["error"]?["type"]?.string ?? "error",
                                 message: event["error"]?["message"]?.string ?? "The Claude API reported an error.", retryAfter: nil)
        default: break
        }
        return []
    }

    private mutating func readUsage(_ u: JSONValue?) {
        guard let u else { return }
        usage.input = u["input_tokens"]?.integer ?? usage.input
        usage.output = u["output_tokens"]?.integer ?? usage.output
        usage.cacheRead = u["cache_read_input_tokens"]?.integer ?? usage.cacheRead
        usage.cacheWrite = u["cache_creation_input_tokens"]?.integer ?? usage.cacheWrite
    }

    /// Completed blocks in order. Blank text is left out because the API rejects it. A reply that was cut off
    /// before it said or did anything returns nothing, so no half message enters the history.
    public var content: [JSONValue] {
        let blocks = done.sorted { $0.0 < $1.0 }.map(\.1).filter {
            !($0["type"]?.string == "text" && ($0["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let useful = blocks.contains { $0["type"]?.string != "thinking" && $0["type"]?.string != "redacted_thinking" }
        return useful ? blocks : []
    }
}

public enum ModelError: Error, Sendable, Equatable {
    case notConnected
    case network(String)
    case api(status: Int, type: String, message: String, retryAfter: Double?)
    /// The API can't go on from the conversation it kept. It says so before Claude starts.
    case thread(_ code: String, _ message: String)

    /// The connection broke, so the API may have taken the request and even answered it.
    var mayHaveArrived: Bool {
        switch self {
        case .network, .api(0, _, _, _): return true
        default: return false
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .notConnected, .thread: return false
        case .network: return true
        case .api(let status, let type, _, _):
            return status == 429 || status == 408 || status >= 500 || type == "overloaded_error"
        }
    }

    public var friendly: String {
        switch self {
        case .notConnected: return "Connect Claude in Settings to start."
        case .network(let m): return "Can’t reach Claude. \(m)"
        case .api(401, _, _, _): return "Claude didn’t accept your sign-in or API key. Connect again in Settings."
        case .api(_, _, let m, _) where m.localizedCaseInsensitiveContains("credit balance"):
            return "Your Claude Console account has no API credits left. Max and Ultra plans include some each month: claim them on claude.ai under Settings, Billing."
        case .api(429, _, _, _): return "You’ve hit your Claude API rate limit. Try again in a moment."
        case .api(_, "overloaded_error", _, _), .api(529, _, _, _): return "Claude is busy right now. Try again in a moment."
        case .api(_, _, let m, _), .thread(_, let m): return m
        }
    }
}
