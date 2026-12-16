import AppKit

/// Follows macOS's own question about one app, using nothing but which of its windows are on screen.
///
/// macOS does not say whether it showed the question, and its window can end up behind others. Without this,
/// the person would see Claude stop and not know that an answer is wanted, or where.
public struct AccessQuestion: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case asking
        /// On screen, at this place in global top-left coordinates.
        case shown(CGRect)
        /// macOS showed nothing, as it does for an app that is not on our list in System Settings. Only adding it there helps.
        case missing
        /// The person closed it. If macOS still does not let us in, that was a no.
        case closed

        var name: String { switch self { case .asking: "asking"; case .shown: "shown"; case .missing: "not shown"; case .closed: "closed" } }
    }

    public private(set) var stage = Stage.asking
    private let before: Set<Int>
    private var lastSeen = Duration.zero

    static let showsWithin = Duration.seconds(3), closesWithin = Duration.seconds(1)

    /// `before` are the question windows that were already open, for example one left over from another permission.
    init(before: Set<Int>) { self.before = before }

    /// `elapsed` is the time since macOS was asked.
    mutating func look(_ windows: [Int: CGRect], elapsed: Duration) {
        if let (_, frame) = windows.filter({ !before.contains($0.key) }).max(by: { $0.key < $1.key }) {
            stage = .shown(frame)
            lastSeen = elapsed
            return
        }
        switch stage {
        case .asking where elapsed > Self.showsWithin: stage = .missing
        case .shown where elapsed - lastSeen > Self.closesWithin: stage = .closed
        default: break
        }
    }

    // MARK: The real windows

    private static let asker = "com.apple.accessibility.universalAccessAuthWarn"

    static func windows() -> [Int: CGRect] {
        let askers = Set(NSRunningApplication.runningApplications(withBundleIdentifier: asker).map(\.processIdentifier))
        guard !askers.isEmpty else { return [:] }
        var found: [Int: CGRect] = [:]
        for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [] {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, askers.contains(pid), let id = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b) else { continue }
            found[id] = frame
        }
        return found
    }

    /// Brings macOS's window in front of the others. Answering it is up to the person.
    @MainActor public static func bringForward() {
        NSRunningApplication.runningApplications(withBundleIdentifier: asker).first?.activate()
    }
}
