import Foundation

/// Decides when the app may stop watching the screen and the person's input: a while after the last use, and never
/// during a connected app's call. It lives on the main actor, so the watch ends either before a call, which then
/// starts it again, or after one. Never in between.
@MainActor public final class WatchTimer {
    public struct Steps {
        /// The connected app that may use the Mac now. nil after Stop and during the person's own request.
        public var guest: @MainActor () -> Requester?
        /// Start watching. A call is about to run.
        public var start: @MainActor () -> Void
        /// The connected app has nothing to do for now.
        public var pause: @MainActor () -> Void
        /// Stop watching.
        public var stop: @MainActor () async -> Void
        public init(guest: @escaping @MainActor () -> Requester?, start: @escaping @MainActor () -> Void,
                    pause: @escaping @MainActor () -> Void, stop: @escaping @MainActor () async -> Void) {
            self.guest = guest; self.start = start; self.pause = pause; self.stop = stop
        }
    }

    /// A connected app can stay connected all day, so the app stops watching this long after its last call.
    public static let patience = Duration.seconds(30)

    private let steps: Steps
    private let sleep: @Sendable (Duration) async throws -> Void
    /// True while a connected app's call runs.
    public private(set) var isInUse = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var countdown: Task<Void, Never>?
    /// Asked for during a call. The time starts when the call ends.
    private var pending: Duration?

    public init(_ steps: Steps, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.steps = steps; self.sleep = sleep
    }

    /// Asks the person whether a connected app may use the Mac, and if so hands it over. nil if someone else has the Mac,
    /// before they are asked or by the time they answer: the app let in before may have started a call meanwhile.
    public func admit(unless isTaken: @MainActor () -> Bool, ask: @MainActor () async -> Bool, take: @MainActor () -> Void) async -> Bool? {
        guard !isInUse, !isTaken() else { return nil }
        guard await ask() else { return false }
        guard !isInUse, !isTaken() else { return nil }
        take()
        return true
    }

    /// Waits until a call that runs is over, and a rest that has begun too. For whoever has the Mac next.
    public func untilFree() async {
        while isInUse { await withCheckedContinuation { waiting.append($0) } }
        if let countdown, countdown.isCancelled { await countdown.value }
    }

    /// Lets a call run, with the watch on. One at a time. False if the person has pressed Stop or let someone else in since it was approved.
    public func begin(_ client: Requester) async -> Bool {
        guard !isInUse, steps.guest() == client else { return false }
        isInUse = true
        countdown?.cancel()
        await countdown?.value  // if it has already begun to stop, it must not stop what this call starts
        guard steps.guest() == client else { end(); return false }
        steps.start()
        return true
    }

    /// The call is over, however it went.
    public func end() {
        isInUse = false
        for w in waiting { w.resume() }
        waiting = []
        if steps.guest() != nil { steps.pause(); stop(after: Self.patience) }
        else if let pending { stop(after: pending) }
    }

    public func stop(after delay: Duration) {
        keepOn()
        guard !isInUse else { pending = delay; return }
        let last = countdown
        countdown = Task { [steps, sleep] in
            await last?.value
            try? await sleep(delay)
            if !Task.isCancelled { await steps.stop() }
        }
    }

    public func keepOn() {
        countdown?.cancel()
        pending = nil
    }
}
