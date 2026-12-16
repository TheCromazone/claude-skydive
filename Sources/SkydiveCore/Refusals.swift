import Foundation

/// Who wants to use the Mac. Two with the same name are still two: only `id` says who it is.
public struct Requester: Hashable, Sendable {
    public let id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
    /// The person's own request, typed or spoken into the panel.
    public static let person = Requester(id: "person", name: "Claude")

    public static func == (a: Requester, b: Requester) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// Something the person said no to, stopped, or left unanswered: one app, or the connection itself.
public struct Refusal: Hashable, Sendable {
    public let requester: Requester
    /// nil for the connection itself.
    public let bundleID: String?
    public let appName: String
    public init(requester: Requester, app: TargetInfo? = nil) {
        self.requester = requester; bundleID = app?.bundleID.lowercased(); appName = app?.appName ?? ""
    }
    public static func == (a: Refusal, b: Refusal) -> Bool { a.requester == b.requester && a.bundleID == b.bundleID }
    public func hash(into h: inout Hasher) { h.combine(requester); h.combine(bundleID) }
}

/// Remembers each no for the one who got it, so a retry is turned down without asking the person again.
/// Only the person can lift one.
public final class Refusals: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Refusal] = []
    /// Called with the whole list after every change.
    public var onChange: (@Sendable ([Refusal]) -> Void)?
    public init() {}

    public func contains(_ r: Refusal) -> Bool { lock.withLock { all.contains(r) } }
    public func add(_ r: Refusal) { change { if !$0.contains(r) { $0.append(r) } } }
    public func lift(_ r: Refusal) { change { $0.removeAll { $0 == r } } }
    public func drop(where gone: (Requester) -> Bool) { change { $0.removeAll { gone($0.requester) } } }

    private func change(_ edit: (inout [Refusal]) -> Void) {
        let (now, changed) = lock.withLock { () -> ([Refusal], Bool) in
            let before = all
            edit(&all)
            return (all, all != before)
        }
        if changed { onChange?(now) }
    }
}
