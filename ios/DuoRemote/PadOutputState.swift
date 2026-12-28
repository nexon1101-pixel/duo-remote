import Foundation

/// ゲームパッドの状態。0.001 より細かい違いは、同じとみなす
struct PadSnapshot: Equatable {
    let buttons: Int
    let lx: Double
    let ly: Double
    let rx: Double
    let ry: Double
    let lt: Double
    let rt: Double

    static let zero = PadSnapshot(buttons: 0, lx: 0, ly: 0, rx: 0, ry: 0, lt: 0, rt: 0)

    init(buttons: Int, lx: Double, ly: Double, rx: Double, ry: Double, lt: Double, rt: Double) {
        func q(_ v: Double) -> Double {
            guard v.isFinite else { return 0 }
            return (v * 1000).rounded() / 1000
        }
        self.buttons = buttons
        self.lx = q(lx)
        self.ly = q(ly)
        self.rx = q(rx)
        self.ry = q(ry)
        self.lt = q(lt)
        self.rt = q(rt)
    }
}


/// 間引き中の最後の状態を管理する。姿勢変更や操作面の変更は中立化だけを行い、
/// PCに作ったデバイスは接続中のままにする。本当に無効化するときだけ detach する。
struct PadOutputState {
    static let interval: TimeInterval = 1.0 / 120.0

    enum Decision: Equatable {
        case none
        case send(PadSnapshot)
        case wait(TimeInterval)
    }

    private(set) var last = PadSnapshot.zero
    private(set) var lastSentAt: TimeInterval = 0
    private(set) var pending: PadSnapshot?
    private(set) var hasDevice = false

    mutating func enqueue(_ snapshot: PadSnapshot, at now: TimeInterval) -> Decision {
        if snapshot == last && pending == nil { return .none }
        let delay = lastSentAt + Self.interval - now
        if delay <= 0 {
            pending = nil
            return record(snapshot, at: now).map { .send($0) } ?? .none
        }
        pending = snapshot
        return .wait(delay)
    }

    private mutating func record(_ snapshot: PadSnapshot, at now: TimeInterval) -> PadSnapshot? {
        lastSentAt = now
        guard snapshot != last else { return nil }
        last = snapshot
        hasDevice = true
        return snapshot
    }

    mutating func flush(at now: TimeInterval) -> PadSnapshot? {
        guard let snapshot = pending else { return nil }
        pending = nil
        return record(snapshot, at: now)
    }

    /// 古い送信予約を破棄。以前送った非中立状態があれば、間引かずにゼロを送る。
    /// ゼロだけのために新しいデバイスを作ることはなく、既存デバイスは保持する。
    mutating func neutralize(at now: TimeInterval) -> PadSnapshot? {
        pending = nil
        guard hasDevice, last != .zero else { return nil }
        last = .zero
        lastSentAt = now
        return .zero
    }

    /// 明示的な無効化または切断。取り外し通知が必要かを返す。
    mutating func detach() -> Bool {
        let needed = hasDevice
        self = PadOutputState()
        return needed
    }
}
