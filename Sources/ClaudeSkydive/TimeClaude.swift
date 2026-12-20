import AppKit
import SkydiveCore
import SkydiveMac

/// Measures how long Claude takes to start answering, in the ways the app could ask. The only helper that uses the network
/// and costs money, so it does nothing without `--pay`. It sends drawn pictures, never the screen.
@MainActor enum TimeClaude {
    private struct Way {
        var name: String, config: FlightConfig, keeps: Bool
        /// Dollars for a million tokens: new, stored in the cache, read from it, written by Claude.
        var price: (Double, Double, Double, Double)
    }
    private static let ways: [Way] = {
        var sonnet = FlightConfig()
        sonnet.model = .sonnet
        let opus = (4.0, 5.0, 0.2, 20.0)
        return [Way(name: "Opus 5.5, everything sent", config: FlightConfig(), keeps: false, price: opus),
                Way(name: "Opus 5.5, conversation kept", config: FlightConfig(), keeps: true, price: opus),
                Way(name: "Sonnet 5.5, everything sent", config: sonnet, keeps: false, price: (2, 2.5, 0.1, 10))]
    }()
    private static let rounds = 3, steps = 8, most = 2.0  // dollars

    private struct Take { var step: Int, megabytes: Double, firstEvent: Double, firstWords: Double, tokens: TokenUsage }

    static func run(_ folder: URL, pay: Bool) async {
        print("\(ways.count) ways, \(rounds) conversations each, \(steps) pictures a conversation. About $1 on the signed-in Claude Console account; it stops at $\(Int(most)).")
        guard pay else { return print("Nothing was sent. Add --pay to run it.") }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let console = ConsoleSignIn()
        let client = AnthropicClient { again in await console.token(fresh: again).map(Credential.token) }
        var takes = ways.map { _ in [Take]() }, spent = 0.0, lines: [String] = []
        // The ways take turns, so a slow quarter of an hour at Anthropic hits all of them.
        for round in 0..<rounds {
            for i in ways.indices.map({ ($0 + round) % ways.count }) {
                let way = ways[i]
                var history: [JSONValue] = [], last: String?
                for step in 1...steps {
                    guard spent < most else { print("Stopped at the limit."); return finish(folder, takes, spent, lines) }
                    let picture = picture(round * 1000 + i * 100 + step)
                    let new: JSONValue = ["role": "user", "content": [Flight.image(picture), ["type": "text", "text": "Which number is in the picture? Answer with the number only, and take no action."]]]
                    history.append(new)
                    let thread: ThreadStep = !way.keeps ? .none : last.map { .resume(after: $0) } ?? .create
                    let request = ModelRequest.build(config: way.config, messages: way.keeps && last != nil ? [new] : history, thread: thread)
                    let size = Double((try? request.body.encoded().count) ?? 0) / 1e6
                    var reply = MessageAssembler(), event: Double?, words: Double?
                    let began = ContinuousClock.now
                    do {
                        for try await e in client.stream(request) {
                            if event == nil { event = (ContinuousClock.now - began).seconds }
                            for case .text in try reply.apply(e) where words == nil { words = (ContinuousClock.now - began).seconds }
                        }
                    } catch { print("\(way.name): \((error as? ModelError)?.friendly ?? "\(error)")"); lines.append("\(way.name), picture \(step): failed"); break }
                    let u = reply.usage
                    spent += (Double(u.input) * way.price.0 + Double(u.cacheWrite) * way.price.1 + Double(u.cacheRead) * way.price.2 + Double(u.output) * way.price.3) / 1e6
                    takes[i].append(.init(step: step, megabytes: size, firstEvent: event ?? 0, firstWords: words ?? 0, tokens: u))
                    lines.append(String(format: "%@, conversation %d, picture %d: %.2f MB sent, first event %.2f s, first words %.2f s, tokens %d new %d stored %d cached %d written",
                                        way.name, round + 1, step, size, event ?? 0, words ?? 0, u.input, u.cacheWrite, u.cacheRead, u.output))
                    print(lines.last!)
                    history.append(["role": "assistant", "content": .array(reply.content)])
                    last = reply.id
                }
            }
        }
        finish(folder, takes, spent, lines)
    }

    private static func finish(_ folder: URL, _ takes: [[Take]], _ spent: Double, _ lines: [String]) {
        func middle(_ x: [Double]) -> Double { x.isEmpty ? 0 : x.sorted()[x.count / 2] }
        var table = "| how | requests | first event, median | first words, median | first words, slowest |\n|---|---|---|---|---|\n"
        for (way, t) in zip(ways, takes) {
            table += String(format: "| %@ | %d | %.2f s | %.2f s | %.2f s |\n", way.name, t.count, middle(t.map(\.firstEvent)), middle(t.map(\.firstWords)), t.map(\.firstWords).max() ?? 0)
        }
        table += String(format: "\nAbout $%.2f.\n\n", spent)
        print("\n" + table)
        try? (table + lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("response-times.md"), atomically: true, encoding: .utf8)
    }

    /// About as large as a real picture of the screen, with a number in it.
    private static func picture(_ n: Int) -> Data {
        let size = CGSize(width: 1366, height: 888)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        CGRect(origin: .zero, size: size).fill()
        let words = ["window", "folder", "notes", "draft", "report", "budget", "travel", "photo", "garden", "letter", "meeting", "invoice"]
        for row in 0..<52 {
            let line = (0..<24).map { words[($0 * 7 + row * 5 + n) % words.count] }.joined(separator: " ")
            (line as NSString).draw(at: CGPoint(x: 8, y: Double(row) * 17), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.darkGray])
        }
        NSColor.systemYellow.setFill()
        CGRect(x: 480, y: 380, width: 400, height: 140).fill()
        ("\(n)" as NSString).draw(at: CGPoint(x: 560, y: 400), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 80), .foregroundColor: NSColor.black])
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) ?? Data()
    }
}
