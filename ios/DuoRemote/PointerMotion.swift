import Foundation

/// 指の動きを、カーソルの動き（表示している範囲の幅・高さを1とした割合）に変える。
/// トラックパッドと、キーボードのスペース長押し（キー面をパッドにする）で、同じものを使い、
/// 同じ指の動きなら、どちらでも同じだけカーソルが動くようにする。
///
/// - 動く量は、面の大きさではなく、決まった長さ（referencePoints）を基準にする。
///   面ごとに幅が違っても、指を同じだけ動かせば、同じだけ動く
/// - 速く動かすほど、多めに動かす（加速）
/// - 設定の速さ（speed）を、最後に掛ける
struct PointerMotion {
    /// 設定の保存先（UserDefaults のキー）と、選べる範囲
    static let speedKey = "pointerSpeed"
    static let defaultSpeed = 1.0
    static let minSpeed = 0.5
    static let maxSpeed = 3.0

    /// 指をこの長さ（ポイント）動かすと、ゆっくり動かしたとき、表示している範囲の幅1つ分動く。
    /// 今までの半開きのパッド（動かす面の幅 350 ほど × 2.5）に合わせた
    static let referencePoints = 900.0
    /// 加速の倍率の範囲と、加速が始まる速さ・倍率が上限になる速さ（ポイント／秒）
    static let minGain = 1.0
    static let maxGain = 2.5
    static let gainStartSpeed = 200.0
    static let gainFullSpeed = 2000.0
    /// 映像の大きさが分からないときの、縦横の比（高さ÷幅）
    static let fallbackAspect = 9.0 / 16.0

    private var smoothedSpeed = 0.0
    private var lastTime: Double?

    /// 指を置き直したとき（動かし始め）に呼ぶ。前の動きの速さを持ち越さない
    mutating func reset(at time: Double? = nil) {
        smoothedSpeed = 0
        lastTime = time
    }

    /// 設定の速さを、選べる範囲に収める。0（まだ保存していない）は、初めの値にする
    static func clampedSpeed(_ value: Double) -> Double {
        guard value > 0, value.isFinite else { return defaultSpeed }
        return min(max(value, minSpeed), maxSpeed)
    }

    /// 加速の倍率。速さ（ポイント／秒）から求める
    static func gain(forSpeed speed: Double) -> Double {
        let ramp = (speed - gainStartSpeed) / (gainFullSpeed - gainStartSpeed)
        return minGain + (maxGain - minGain) * min(max(ramp, 0), 1)
    }

    /// 縦横の比（高さ÷幅）。分からないときは 16:9 とする
    static func aspect(width: Double, height: Double) -> Double {
        width > 0 && height > 0 ? height / width : fallbackAspect
    }

    /// 指の動き（ポイント）を、カーソルの動き（割合）にする
    /// - time: その動きの時刻（秒）。速さを求めるのに使う
    /// - speed: 設定の速さ
    /// - aspect: 映像の縦横の比（高さ÷幅）
    mutating func step(dx: Double, dy: Double, time: Double, speed: Double, aspect: Double) -> (dx: Double, dy: Double) {
        let dt = max(time - (lastTime ?? time), 1.0 / 240)
        lastTime = time
        let instant = hypot(dx, dy) / dt
        smoothedSpeed = smoothedSpeed * 0.6 + instant * 0.4
        let scale = Self.gain(forSpeed: smoothedSpeed) * Self.clampedSpeed(speed) / Self.referencePoints
        let ratio = aspect > 0 && aspect.isFinite ? aspect : Self.fallbackAspect
        return (dx * scale, dy * scale / ratio)
    }
}
