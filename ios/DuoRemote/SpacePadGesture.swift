// The space key owns this gesture until that exact contact ends. UIKit forwards
// touch samples; no recognizer races a key-down against the hold timer.
struct SpacePadPoint: Equatable {
    var x: Double
    var y: Double
}

struct SpacePadGesture<ID: Hashable> {
    enum Motion: Equatable {
        case move(SpacePadPoint), scroll(SpacePadPoint)
    }
    enum End: Equatable { case ordinary, consumed, tapSpace }

    private(set) var owner: ID?
    private(set) var engaged = false
    private var points: [ID: SpacePadPoint] = [:]
    private var origin = SpacePadPoint(x: 0, y: 0)
    private var tapAllowed = false
    private var beganAt = 0.0
    static var holdSeconds: Double { 0.45 }

    // Don't intercept a chord or change the meaning of held Space in games.
    mutating func arm(_ id: ID, at point: SpacePadPoint, time: Double = 0, eligible: Bool) -> Bool {
        guard eligible, owner == nil, points.isEmpty else { return false }
        owner = id
        origin = point
        beganAt = time
        points[id] = point
        tapAllowed = true
        return true
    }

    mutating func holdElapsed(_ id: ID) -> Bool {
        guard owner == id, !engaged else { return false }
        engaged = true
        tapAllowed = false
        return true
    }

    // The run loop may deliver a later touch before the scheduled hold callback.
    // Use the touch event's uptime, rather than the scheduler's delivery order.
    mutating func advance(to time: Double) -> Bool {
        guard let owner, time >= beganAt + Self.holdSeconds else { return false }
        return holdElapsed(owner)
    }

    // A second key before the timeout is normal typing. Commit the pending
    // space *before* that key, instead of inserting it at finger-up out of order.
    mutating func interruptPendingTap() -> Bool {
        guard owner != nil, !engaged else { return false }
        let commit = tapAllowed
        reset()
        return commit
    }

    mutating func join(_ id: ID, at point: SpacePadPoint, time: Double? = nil) -> Bool {
        if let time { _ = advance(to: time) }
        guard engaged, points[id] == nil else { return false }
        points[id] = point
        return true
    }

    mutating func moved(_ changes: [ID: SpacePadPoint]) -> Motion? {
        var dx = 0.0, dy = 0.0
        for (id, new) in changes {
            guard let old = points[id] else { continue }
            points[id] = new
            dx += new.x - old.x
            dy += new.y - old.y
            if id == owner, !engaged {
                let x = new.x - origin.x, y = new.y - origin.y
                if x*x + y*y > 12*12 { tapAllowed = false }
            }
        }
        guard engaged, dx != 0 || dy != 0 else { return nil }
        switch points.count {
        case 1: return .move(SpacePadPoint(x: dx, y: dy))
        case 2: return .scroll(SpacePadPoint(x: dx / 2, y: dy / 2))
        default: return nil
        }
    }

    mutating func end(_ id: ID, at point: SpacePadPoint? = nil, time: Double? = nil) -> End {
        guard points.removeValue(forKey: id) != nil else { return .ordinary }
        guard owner == id else { return .consumed }
        // A busy UI thread may receive up before the scheduled timer, and
        // a fast drag can end without a final moved sample. Neither is a tap.
        if let time, time >= beganAt + Self.holdSeconds { tapAllowed = false }
        if let point {
            let x = point.x - origin.x, y = point.y - origin.y
            if x*x + y*y > 12*12 { tapAllowed = false }
        }
        let result: End = tapAllowed && !engaged ? .tapSpace : .consumed
        // Surviving contacts stay consumed until their own up. They neither
        // type nor turn into a one-finger mouse drag after the anchor lifts.
        owner = nil
        engaged = false
        tapAllowed = false
        return result
    }

    mutating func reset() {
        owner = nil
        engaged = false
        tapAllowed = false
        points.removeAll(keepingCapacity: true)
    }
}
