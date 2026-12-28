// swiftc -parse-as-library ios/DuoRemote/PointerMotion.swift tests/ios/PointerMotionChecks.swift -o /tmp/pointer-check && /tmp/pointer-check
import Foundation

@main struct PointerMotionChecks {
    static func main() {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            guard condition() else { fatalError("FAIL " + name) }
            count += 1
            print("PASS " + name)
        }
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

        // パッドとスペース長押しは、同じ指の動きなら同じだけ動く（面の大きさを使わない）
        var pad = PointerMotion(), space = PointerMotion()
        pad.reset(at: 0); space.reset(at: 0)
        let a = pad.step(dx: 3, dy: 2, time: 0.1, speed: 1, aspect: 9.0 / 16.0)
        let b = space.step(dx: 3, dy: 2, time: 0.1, speed: 1, aspect: 9.0 / 16.0)
        check(near(a.dx, b.dx) && near(a.dy, b.dy), "パッドと長押しで同じ動き")

        // ゆっくり動かすと加速しない。referencePoints で幅1つ分
        var slow = PointerMotion(); slow.reset(at: 0)
        let s = slow.step(dx: 9, dy: 0, time: 0.1, speed: 1, aspect: 9.0 / 16.0)
        check(near(s.dx, 9 / PointerMotion.referencePoints), "ゆっくりは加速なし")

        // 設定の速さを掛ける
        var fast = PointerMotion(); fast.reset(at: 0)
        let f = fast.step(dx: 9, dy: 0, time: 0.1, speed: 2, aspect: 9.0 / 16.0)
        check(near(f.dx, s.dx * 2), "速さ2倍で2倍動く")

        // 速く動かすと多めに動く（上限あり）
        check(near(PointerMotion.gain(forSpeed: 0), 1), "加速の下限")
        check(near(PointerMotion.gain(forSpeed: 99_999), 2.5), "加速の上限")
        check(PointerMotion.gain(forSpeed: 1000) > 1 && PointerMotion.gain(forSpeed: 1000) < 2.5, "加速の途中")

        // 縦は映像の縦横比で直し、横と同じ長さに動かす
        var v = PointerMotion(); v.reset(at: 0)
        let d = v.step(dx: 0, dy: 9, time: 0.1, speed: 1, aspect: 0.5)
        check(near(d.dy, 9 / PointerMotion.referencePoints / 0.5), "縦は縦横比で直す")

        // 設定の値は範囲に収める。未保存（0）は 1倍
        check(PointerMotion.clampedSpeed(0) == 1, "未保存は1倍")
        check(PointerMotion.clampedSpeed(10) == PointerMotion.maxSpeed, "上限")
        check(PointerMotion.clampedSpeed(0.1) == PointerMotion.minSpeed, "下限")
        check(near(PointerMotion.aspect(width: 0, height: 0), 9.0 / 16.0), "大きさ不明は16:9")

        // 動かし直すと、前の速さを持ち越さない
        var r = PointerMotion(); r.reset(at: 0)
        _ = r.step(dx: 400, dy: 0, time: 0.01, speed: 1, aspect: 0.5625)
        r.reset(at: 1)
        let after = r.step(dx: 9, dy: 0, time: 1.1, speed: 1, aspect: 0.5625)
        check(near(after.dx, 9 / PointerMotion.referencePoints), "置き直すと加速が戻る")
        print("\(count) checks passed")
    }
}
