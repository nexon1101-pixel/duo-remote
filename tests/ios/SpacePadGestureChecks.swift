// swiftc -parse-as-library ios/DuoRemote/SpacePadGesture.swift tests/ios/SpacePadGestureChecks.swift -o /tmp/duo-spacepad && /tmp/duo-spacepad
@main
enum SpacePadGestureChecks {
    static func main() {
        typealias Pad = SpacePadGesture<Int>
        func p(_ x: Double = 0, _ y: Double = 0) -> SpacePadPoint { SpacePadPoint(x: x, y: y) }
        var checks = 0
        func check(_ name: String, _ test: () -> Bool) {
            precondition(test(), name)
            checks += 1
        }
        var pad = Pad()
        check("disabled game/modified Space follows the ordinary key path") {
            !pad.arm(1, at: p(), eligible: false) && !pad.holdElapsed(1) && pad.end(1) == .ordinary
        }
        check("short Space emits precisely one tap; delayed callback is inert") {
            pad.arm(1, at: p(), eligible: true) && pad.end(1) == .tapSpace &&
            pad.end(1) == .ordinary && !pad.holdElapsed(1)
        }
        check("fast overlapping typing commits Space before the next letter, once") {
            pad.arm(1, at: p(), eligible: true) && pad.interruptPendingTap() &&
            !pad.interruptPendingTap() && !pad.holdElapsed(1) && pad.end(1) == .ordinary
        }
        check("drifting a pending Space never types on release") {
            pad.arm(1, at: p(), eligible: true) && pad.moved([1:p(20,2)]) == nil && pad.end(1) == .consumed
        }
        check("late hold timer never turns a long press into a typed space") {
            pad.arm(1, at: p(), time: 10, eligible: true) &&
            pad.end(1, at: p(), time: 10.46) == .consumed && !pad.holdElapsed(1)
        }
        check("final coordinates suppress a drag even without an intermediate move") {
            pad.arm(1, at: p(), time: 10, eligible: true) &&
            pad.end(1, at: p(21,-1), time: 10.1) == .consumed
        }
        check("additional finger just before deadline keeps normal overlap typing") {
            pad.arm(1, at: p(), time: 10, eligible: true) &&
            !pad.join(2, at: p(20,20), time: 10.449) && !pad.engaged &&
            pad.interruptPendingTap() && !pad.holdElapsed(1)
        }
        check("additional finger at deadline joins pad; late timer and both ups emit nothing") {
            pad.arm(1, at: p(), time: 10, eligible: true) &&
            pad.join(2, at: p(20,20), time: 10 + Pad.holdSeconds) && pad.engaged &&
            !pad.holdElapsed(1) && !pad.interruptPendingTap() &&
            pad.moved([1:p(10,4), 2:p(30,24)]) == .scroll(p(10,4)) &&
            pad.end(1) == .consumed && pad.end(2) == .consumed
        }
        check("first movement after delayed timer starts pad without replaying pending motion") {
            pad.arm(1, at: p(), time: 10, eligible: true) &&
            pad.moved([1:p(20,40)]) == nil && pad.advance(to: 10.6) &&
            pad.moved([1:p(22,43)]) == .move(p(2,3)) &&
            !pad.holdElapsed(1) && pad.end(1) == .consumed
        }
        check("wrong, stale and repeated timers cannot own the pad") {
            pad.arm(1, at: p(), eligible: true) && !pad.holdElapsed(7) && pad.holdElapsed(1) &&
            !pad.holdElapsed(1) && pad.engaged && !pad.interruptPendingTap()
        }
        check("sole contact produces relative deltas, stationary repeats none") {
            pad.moved([1:p(6,-5)]) == .move(p(6,-5)) && pad.moved([1:p(6,-5)]) == nil
        }
        check("second contact doesn't jump the pointer; scrolling uses centroid") {
            pad.join(2, at: p(100,50)) &&
            pad.moved([1:p(6,-5), 2:p(100,50)]) == nil &&
            pad.moved([1:p(8,-2), 2:p(102,53)]) == .scroll(p(2,3)) &&
            pad.moved([2:p(106,53)]) == .scroll(p(2,0))
        }
        check("unrecognized extra fingers suppress movement until released") {
            pad.join(3, at: p(300,100)) && pad.moved([2:p(200,0)]) == nil &&
            pad.end(3) == .consumed && pad.moved([2:p(202,2)]) == .scroll(p(1,1))
        }
        check("lifting the second finger doesn't jump the one-finger pointer") {
            pad.end(2) == .consumed && pad.moved([1:p(9,-1)]) == .move(p(1,1))
        }
        check("release anchor first: no Space, surviving finger can't type") {
            pad.join(4, at: p(0,80)) && pad.end(1) == .consumed && !pad.engaged &&
            pad.moved([4:p(8,90)]) == nil && !pad.arm(5, at: p(), eligible: true) && pad.end(4) == .consumed
        }
        check("reset while pending cancels the timer and never commits Space") {
            guard pad.arm(1, at: p(), eligible: true) else { return false }
            pad.reset()
            return !pad.holdElapsed(1) && !pad.interruptPendingTap() && pad.end(1) == .ordinary
        }
        check("reset while dark discards every old contact, permits a new tap") {
            guard pad.arm(1, at: p(), eligible: true), pad.holdElapsed(1), pad.join(2, at: p()) else { return false }
            pad.reset()
            return !pad.engaged && pad.moved([1:p(5,6),2:p(5,6)]) == nil &&
                pad.end(2) == .ordinary && pad.arm(3, at: p(), eligible: true) && pad.end(3) == .tapSpace
        }
        print("SpacePadGesture: \(checks) PASS")
    }
}
