import AppKit
import CoreImage
import ScreenCaptureKit
import SkydiveCore
import VideoToolbox

public struct DisplayInfo: Sendable, Equatable {
    public var id: CGDirectDisplayID
    public var bounds: CGRect  // global points, top-left origin

    public static func all() -> [DisplayInfo] {
        var n: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetActiveDisplayList(n, &ids, &n)
        return ids.prefix(Int(n)).map { DisplayInfo(id: $0, bounds: CGDisplayBounds($0)) }
    }

    public static func containing(_ p: CGPoint) -> DisplayInfo? { all().first { $0.bounds.contains(p) } ?? all().first }
}

/// Keeps a live view of one display, so the current picture is always ready and nobody waits for a
/// screenshot. The stream only delivers frames when something changes, which also tells us when
/// the screen has settled.
public final class Camera: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private struct State {
        var stream: SCStream?
        var display: DisplayInfo?
        var size = Size(1, 1)
        var frame: CVPixelBuffer?
        var motion = Motion()
        var startedAt = ContinuousClock.now
        /// When the first action since the last picture began.
        var actedAt: ContinuousClock.Instant?
        var hidden: Set<String> = []
    }
    private let lock = NSLock()
    private var state = State()
    private let queue = DispatchQueue(label: "skydive.camera", qos: .userInteractive)
    private let context = CIContext(options: [.cacheIntermediates: false])

    public override init() { super.init() }

    private func read<T>(_ f: (State) -> T) -> T { lock.withLock { f(state) } }
    private func write<T>(_ f: (inout State) -> T) -> T { lock.withLock { f(&state) } }

    public var display: DisplayInfo? { read { $0.display } }

    /// Leaves out our own panels and drawings, and every window of a blocked app.
    private static func filter(for display: SCDisplay, in content: SCShareableContent, hiding: Set<String>) -> SCContentFilter {
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = content.applications.filter { $0.processID == own || hiding.contains($0.bundleIdentifier.lowercased()) }
        return SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: [])
    }

    private static func content() async throws -> SCShareableContent {
        do { return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
        catch { throw ActionError.failed("Claude Skydive needs Screen Recording permission to see your screen.") }
    }

    public func start(display: DisplayInfo, longEdge: Double, hiding: Set<String>) async throws {
        let size = ImageLimits.pictureSize(for: Size(display.bounds.width, display.bounds.height), longEdge: longEdge)
        if read({ $0.stream != nil && $0.display == display && $0.size == size && $0.hidden == hiding }) {
            // Apps opened since the last picture must be hidden too.
            try await refreshFilter()
            return
        }
        await stop()
        let content = try await Self.content()
        guard let sc = content.displays.first(where: { $0.displayID == display.id }) else {
            throw ActionError.failed("That display is not available.")
        }
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.scalesToFit = true
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 4
        let stream = SCStream(filter: Self.filter(for: sc, in: content, hiding: hiding), configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        write { $0.frame = nil; $0.display = display; $0.size = size; $0.hidden = hiding; $0.stream = stream
                $0.motion.reset(width: config.width, height: config.height); $0.startedAt = .now; $0.actedAt = nil }
        do { try await stream.startCapture() } catch {
            write { $0 = State() }
            throw ActionError.failed("Couldn’t watch the screen: \(error.localizedDescription)")
        }
    }

    private func refreshFilter() async throws {
        let (stream, display, hidden) = read { ($0.stream, $0.display, $0.hidden) }
        guard let stream, let display else { return }
        let content = try await Self.content()
        guard let sc = content.displays.first(where: { $0.displayID == display.id }) else { return }
        try? await stream.updateContentFilter(Self.filter(for: sc, in: content, hiding: hidden))
    }

    public func stop() async {
        let old = write { s -> SCStream? in defer { s = State() }; return s.stream }
        try? await old?.stopCapture()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let buffer = sample.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        // macOS also sends a frame when only a window we leave out has changed, so compare the pictures themselves.
        let changed = read { $0.stream === stream ? $0.frame : nil }.flatMap { Motion.difference($0, buffer) } ?? []
        write { guard $0.stream === stream else { return }; $0.frame = buffer; $0.motion.note(changed, at: .now) }
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        write { if $0.stream === stream { $0 = State() } }
    }

    /// Call before each action. What is already moving by then is not a reaction to it.
    public func actionStarts() { write { if $0.actedAt == nil { $0.actedAt = .now } } }

    /// Whether the screen has changed for good since `start`, so that waiting longer would only cost time.
    public func hasArrived(since start: ContinuousClock.Instant) -> Bool { read { $0.motion.hasArrived(since: start, at: .now) } }

    /// How long a picture may wait for the screen to settle. The second is for when the person is waiting for an answer.
    static let patience = Duration.milliseconds(900), hurry = Duration.milliseconds(250)

    /// The newest picture. `settled` waits until the screen has stopped changing, up to a limit, so
    /// video or a spinner cannot hold things up.
    public func picture(settled: Bool, hurry: Bool = false) async throws -> (Data, DisplayMapper) {
        let began = ContinuousClock.now, limit = hurry ? Self.hurry : Self.patience
        if settled {
            try await Task.sleep(for: .milliseconds(70))  // time for the app to start reacting
            let acted = read { $0.actedAt }
            while ContinuousClock.now - began < limit, !read({ s in
                let now = ContinuousClock.now
                return now - s.startedAt >= .milliseconds(110) && s.motion.isSettled(since: acted, waited: now - began, at: now)
            }) {
                try await Task.sleep(for: .milliseconds(15))
            }
            if !hurry, ContinuousClock.now - began >= limit {
                let r = read { $0.motion.area(since: acted, after: .now - .milliseconds(110)) }
                log.notice("screen kept changing, last at \(r.isNull ? "unknown" : "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))", privacy: .public)")
            }
        }
        while read({ $0.frame == nil && $0.stream != nil }), ContinuousClock.now - began < .seconds(3) {
            try await Task.sleep(for: .milliseconds(15))
        }
        let s = write { s -> State in if settled { s.actedAt = nil }; return s }
        guard let frame = s.frame, let display = s.display else {
            throw ActionError.failed("The screen can’t be seen right now. It may be locked, or Screen Recording may be off.")
        }
        let image = CIImage(cvPixelBuffer: frame)
        return (try jpeg(image), DisplayMapper(image: s.size, display: Rect(display.bounds.minX, display.bounds.minY, display.bounds.width, display.bounds.height)))
    }

    private func jpeg(_ image: CIImage) throws -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = context.jpegRepresentation(of: image, colorSpace: space, options: [key: 0.78]) else {
            throw ActionError.failed("Couldn’t encode the picture.")
        }
        return data
    }

    /// A full-resolution look at part of the screen. It does not need the live view, which may be off.
    public func zoom(_ region: Rect, mapper: DisplayMapper, display: DisplayInfo, hiding hidden: Set<String>) async throws -> Data {
        let content = try await Self.content()
        guard let sc = content.displays.first(where: { $0.displayID == display.id }) else { throw ActionError.failed("That display is not available.") }
        let a = mapper.toScreen(Point(region.x, region.y)), b = mapper.toScreen(Point(region.x + region.width, region.y + region.height))
        let filter = Self.filter(for: sc, in: content, hiding: hidden)
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: a.x - display.bounds.minX, y: a.y - display.bounds.minY, width: max(b.x - a.x, 8), height: max(b.y - a.y, 8))
        let scale = Double(filter.pointPixelScale)
        let size = ImageLimits.pictureSize(for: Size(config.sourceRect.width * scale, config.sourceRect.height * scale), longEdge: 1568)
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try jpeg(CIImage(cgImage: image))
    }
}
