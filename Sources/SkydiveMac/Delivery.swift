import CoreGraphics

/// macOS drops input it does not allow without saying so. Its own event counters tell what got through.
struct Delivery {
    struct Count: Equatable { var moves = 0, presses = 0 }
    var read: (CGEventSourceStateID, CGEventType) -> UInt32 = { CGEventSource.counterForEventType($0, eventType: $1) }

    private static let moves: [CGEventType] = [.mouseMoved, .leftMouseDragged]
    private static let presses: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
                                                 .scrollWheel, .keyDown, .keyUp, .flagsChanged]

    /// Input sent in at the session level skips the hardware level, so taking the hardware count away leaves out the person's own.
    func count(appByApp: Bool) -> Count {
        func sum(_ types: [CGEventType]) -> Int {
            types.reduce(0) { n, t in
                let session = Int(read(.combinedSessionState, t))
                return n + session - (appByApp ? Int(read(.hidSystemState, t)) : 0)
            }
        }
        return Count(moves: sum(Self.moves), presses: sum(Self.presses))
    }
}
