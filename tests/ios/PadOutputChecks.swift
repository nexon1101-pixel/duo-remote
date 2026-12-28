// swiftc -parse-as-library ios/DuoRemote/PadOutputState.swift tests/ios/PadOutputChecks.swift -o /tmp/duo-pad-output && /tmp/duo-pad-output
import Foundation

@main enum PadOutputChecks {
    static func main() {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            precondition(condition(), name)
            count += 1
            print("PASS " + name)
        }
        func snapshot(_ buttons: Int, _ axis: Double) -> PadSnapshot {
            PadSnapshot(buttons: buttons, lx: axis, ly: 0, rx: 0, ry: -axis, lt: axis, rt: 0)
        }
        let held = snapshot(0x1000, 0.75)
        let queued = snapshot(0x2000, 0.25)
        var state = PadOutputState()
        check(state.neutralize(at: 1) == nil && !state.hasDevice, "neutral on idle does not create a pad")
        check(state.enqueue(.zero, at: 2) == .none && !state.hasDevice, "initial zero does not create a pad")
        check(state.enqueue(held, at: 2) == .send(held) && state.hasDevice, "first live input creates logical device")
        if case .wait = state.enqueue(queued, at: 2.001) {} else { preconditionFailure("expected throttled state") }
        check(state.pending == queued && state.last == held, "rapid input is queued")
        check(state.neutralize(at: 2.002) == .zero, "posture change sends zero immediately despite throttle")
        check(state.last == .zero && state.hasDevice && state.pending == nil, "same device stays attached and queue is cleared")
        check(state.flush(at: 2.1) == nil, "old delayed callback cannot replay input")
        check(state.neutralize(at: 2.1) == nil && state.hasDevice, "duplicate boundary keeps device")
        check(state.enqueue(queued, at: 2.2) == .send(queued) && state.hasDevice, "fresh input works after boundary")
        check(state.enqueue(.zero, at: 2.3) == .send(.zero) && state.hasDevice, "normal release is zero not detach")
        if case .wait = state.enqueue(held, at: 2.301) {} else { preconditionFailure("expected queued held state") }
        check(state.neutralize(at: 2.302) == nil && state.pending == nil && state.hasDevice, "zero with delayed future down drops delayed input, keeps device")
        check(state.flush(at: 2.4) == nil, "second delayed callback cannot replay")
        check(state.detach() && !state.hasDevice, "explicit disable detaches once")
        check(!state.detach() && state.pending == nil, "duplicate disconnect does not detach again")
        check(state.enqueue(held, at: 3) == .send(held), "new session or explicit enable accepts a new pad")
        print("Pad output state: " + String(count) + " PASS / 0 FAIL")
    }
}
