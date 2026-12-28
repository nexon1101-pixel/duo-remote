import SwiftUI
import UIKit

/// ノートパソコンのような、映像とは別の場所に置くトラックパッド。
/// 半開きの Duo の下の画面と、重ねて出す形（OverlayTrackpad）で使う。
///
/// - 1本指で動かす＝カーソルを動かす（速く動かすほど、多めに動く）
/// - 1本指でタップ＝左クリック、2本指でタップ＝右クリック、3本指でタップ＝カーソルを、見えている映像の真ん中に持ってくる
/// - 2本指で動かす＝スクロール（指を離したあとも、少し流れ続ける）。映像を拡大しているときは、スクロールではなく、映像を映す位置を動かす
/// - 右端の細い帯を、1本指で上下になぞる＝スクロール（はじいて指を止めたままにすると、その向きに進み続ける。指を離したあとも、少し流れ続ける）
/// - 長押ししてから動かす＝左ボタンを押したまま動かす（ドラッグ）
/// - クリックの場所（文字は出さず、薄い線で分ける）。押している間だけ、ボタンを押した状態にする。
///   押したまま、パッドを別の指で動かすと、ドラッグになる。場所は、使い方で変える（ClickZoneLayout）
///   - 半開きの下の画面: 左端が左ボタン、右端が右ボタン（両手の親指で持つ形に合わせる）
///   - 重ねて出す形: パッドの下の3割を、左半分と右半分に分ける
///   - 半開きの下の画面（左右に分けた形）: パッドの下の低い帯を、左半分と右半分に分ける
struct TrackpadPad: View {
    /// 制御メッセージを送る（RemoteSession.send と同じ形）
    let send: @MainActor ([String: Any]) -> Void
    /// クリックの場所を、どこに置くか
    var zones: ClickZoneLayout = .bottom
    /// 映像の大きさ（縦の動きを直すのに使う）。分からないときは 16:9 とする
    var videoSize: CGSize = .zero
    @State private var inputRevision = 0

    /// 下に置くときの、パッド全体に対する高さの割合と、高さの下限（ポイント）
    private static let zoneFraction: CGFloat = 0.3
    private static let zoneMinHeight: CGFloat = 48
    /// 左右の端に置くときの、パッド全体に対する幅の割合と、幅の下限（ポイント）
    private static let sideFraction: CGFloat = 0.2
    private static let sideMinWidth: CGFloat = 56
    /// bottomBand のときの、下のクリックの帯の高さ（ポイント）
    private static let bandHeight: CGFloat = 44
    /// スクロールの帯の幅（ポイント）
    private static let scrollStripWidth: CGFloat = 40

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous)
        ZStack {
            Color.clear
                .glass(in: shape)
            // カーソルを動かす部分と、クリックの場所は、重ならないように分ける。
            // 重なると、クリックの場所を押したとき、下のパッドが、カーソルを動かしてしまう
            GeometryReader { proxy in
                switch zones {
                case .bottom:
                    let zone = min(max(proxy.size.height * Self.zoneFraction, Self.zoneMinHeight), proxy.size.height * 0.5)
                    VStack(spacing: 0) {
                        movePad.frame(height: proxy.size.height - zone)
                        ClickZones(send: send)
                            .frame(height: zone)
                    }
                case .bottomBand:
                    let zone = min(Self.bandHeight, proxy.size.height * 0.3)
                    VStack(spacing: 0) {
                        movePad.frame(height: proxy.size.height - zone)
                        ClickZones(send: send)
                            .frame(height: zone)
                    }
                case .sides:
                    let zone = min(max(proxy.size.width * Self.sideFraction, Self.sideMinWidth), proxy.size.width * 0.3)
                    HStack(spacing: 0) {
                        ClickZone(button: "left", send: send)
                            .frame(width: zone)
                        divider(vertical: true)
                        movePad
                        divider(vertical: true)
                        ClickZone(button: "right", send: send)
                            .frame(width: zone)
                    }
                }
            }
            .id(inputRevision)
        }
        .onReceive(NotificationCenter.default.publisher(for: .duoInputBoundary)) { _ in inputRevision += 1 }
        .clipShape(shape)
        .contentShape(shape)
    }

    /// カーソルを動かす部分（タッチを受け取る面）。面そのものがパッドなので、大きな絵は置かない
    private var movePad: some View {
        HStack(spacing: 0) {
            TrackpadSurface(send: send, videoSize: videoSize)
            // 右端は、1本指でスクロールする細い帯。2本指のスクロールが難しい、小さいパッドでも使える
            divider(vertical: true)
            ScrollStrip(send: send)
                .frame(width: Self.scrollStripWidth)
        }
    }

    /// 区切りは、端まで引かず、薄く短くする
    private func divider(vertical: Bool) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.08))
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .padding(vertical ? .vertical : .horizontal, 18)
    }
}

/// パッドの右端の、1本指でスクロールする帯。上下になぞると、ホイールを回す。
/// 向きは、2本指のスクロールと同じ（指を下に動かすと、画面が上へ動く）
/// はじいて指を止めたままにすると、その向きに進み続ける。指を離したあとも、少し流れ続ける
private struct ScrollStrip: View {
    let send: @MainActor ([String: Any]) -> Void

    @State private var sent: CGFloat = 0 // 送り済みのホイール量（wheelSubdivisions 単位）
    @State private var active = false
    @State private var cancelledDrag = false
    @State private var keepTask: Task<Void, Never>?
    @State private var inertiaTask: Task<Void, Never>?
    /// 指を止めたままにしたとき、進み続ける向き（指を下に動かしたときが 1、上に動かしたときが -1）
    @State private var keepDirection: CGFloat = 0
    /// 指を離した速さを求めるための、最後に指が動いたときの記録
    @State private var sampleTime: Date?
    @State private var sampleTranslation: CGFloat = 0
    @State private var sampleVelocity: CGFloat = 0

    /// 指の動きに対する、スクロール量の倍率（帯が短いので、2本指より少し多めにする）
    private static let gain: CGFloat = 1.5
    /// 指を止めたままにしたとみなす、指の動きの大きさ（ポイント）。これより小さい動きでは、進み続けない
    private static let keepMinDistance: CGFloat = 20
    /// 指が止まってから、進み始めるまでの時間（秒）と、進む間隔（秒）と、1回に進む量（wheelSubdivisions 単位）
    private static let keepDelay: TimeInterval = 0.35
    private static let keepInterval: TimeInterval = 0.05
    private static let keepStep: CGFloat = 3
    /// 指を離したときに、流れ始めるとみなす速さ（ポイント／秒）。2本指のスクロールと同じ
    private static let inertiaMinSpeed: CGFloat = 300

    var body: some View {
        ZStack {
            (active ? Color.accentColor.opacity(0.2) : Color.white.opacity(0.04))
            VStack(spacing: 10) {
                Image(systemName: "chevron.up")
                Image(systemName: "arrow.up.and.down")
                Image(systemName: "chevron.down")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(active ? Color.accentColor : Color.white.opacity(0.3))
            .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 0.12), value: active)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !cancelledDrag else { return }
                    stopInertia()
                    active = true
                    // 指の速さを記録する。少し間があいたときは、その前の動きでまとめて求める
                    if let sampleTime {
                        let dt = CGFloat(value.time.timeIntervalSince(sampleTime))
                        if dt >= 0.01 {
                            let instant = (value.translation.height - sampleTranslation) / dt
                            sampleVelocity = sampleVelocity * 0.5 + instant * 0.5
                            self.sampleTime = value.time
                            sampleTranslation = value.translation.height
                        }
                    } else {
                        sampleTime = value.time
                        sampleTranslation = value.translation.height
                        sampleVelocity = 0
                    }
                    // 指が動いているあいだは、止めたままの続きを始め直す（止まってから数え直す）
                    if value.translation.height >= Self.keepMinDistance {
                        keepDirection = 1
                    } else if value.translation.height <= -Self.keepMinDistance {
                        keepDirection = -1
                    } else {
                        keepDirection = 0
                    }
                    scheduleKeep()
                    let scale = TouchInput.wheelSubdivisions / TouchInput.pointsPerWheelStep * Self.gain
                    let total = (value.translation.height * scale).rounded(.towardZero)
                    let delta = total - sent
                    guard delta != 0 else { return }
                    sent = total
                    send(["t": "scroll", "dx": 0.0, "dy": Double(delta / TouchInput.wheelSubdivisions)])
                }
                .onEnded { value in
                    if cancelledDrag { cancelledDrag = false; return }
                    stopKeep()
                    active = false
                    sent = 0
                    keepDirection = 0
                    // 指が止まってから離したときは、流さない（止めたままの続きと、二重にならないように）
                    var velocity: CGFloat = 0
                    if let sampleTime, value.time.timeIntervalSince(sampleTime) < 0.1 {
                        velocity = sampleVelocity
                    }
                    sampleTime = nil
                    sampleTranslation = 0
                    sampleVelocity = 0
                    startInertia(velocity: velocity)
                }
        )
        .onReceive(NotificationCenter.default.publisher(for: .duoInputBoundary)) { _ in
            cancelledDrag = cancelledDrag || active
            active = false
            sent = 0
            keepDirection = 0
            sampleTime = nil
            sampleTranslation = 0
            sampleVelocity = 0
            stopKeep()
            stopInertia()
        }
        .onDisappear {
            stopKeep()
            stopInertia()
        }
        .accessibilityLabel("スクロール")
    }

    /// 指を止めたままにしたら、その向きにホイールを送り続ける
    private func scheduleKeep() {
        stopKeep()
        guard keepDirection != 0 else { return }
        let direction = keepDirection
        keepTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Self.keepDelay))
            while !Task.isCancelled {
                send(["t": "scroll", "dx": 0.0, "dy": Double(direction * Self.keepStep / TouchInput.wheelSubdivisions)])
                try? await Task.sleep(for: .seconds(Self.keepInterval))
            }
        }
    }

    private func stopKeep() {
        keepTask?.cancel()
        keepTask = nil
    }

    /// 指を離したあとも、だんだん遅くしながらスクロールを続ける（2本指のスクロールと同じ決め方）
    private func startInertia(velocity: CGFloat) {
        stopInertia()
        guard abs(velocity) > Self.inertiaMinSpeed else { return }
        inertiaTask = Task { @MainActor in
            var v = velocity
            var advanced: CGFloat = 0 // 指が離れてから、進んだことにする動きの合計（ポイント）
            var inertiaSent: CGFloat = 0 // 送り済みのホイール量（wheelSubdivisions 単位）
            let frame = 1.0 / 60
            while !Task.isCancelled, abs(v) > 30 {
                try? await Task.sleep(for: .seconds(frame))
                guard !Task.isCancelled else { return }
                advanced += v * frame
                let scale = TouchInput.wheelSubdivisions / TouchInput.pointsPerWheelStep * Self.gain
                let total = (advanced * scale).rounded(.towardZero)
                let delta = total - inertiaSent
                if delta != 0 {
                    inertiaSent = total
                    send(["t": "scroll", "dx": 0.0, "dy": Double(delta / TouchInput.wheelSubdivisions)])
                }
                v *= 0.93
            }
        }
    }

    private func stopInertia() {
        inertiaTask?.cancel()
        inertiaTask = nil
    }
}

/// クリックの場所の置き方
enum ClickZoneLayout {
    /// パッドの下の3割を、左半分と右半分に分ける
    case bottom
    /// パッドの左端と右端
    case sides
    /// パッドの下の、低い帯（44）を、左半分と右半分に分ける。パッドが縦に長いとき、動かす面を広く残す
    case bottomBand
}

/// パッドの下の、左右のクリックの場所。文字は出さず、薄い線で分ける。押している間は、薄く光る
private struct ClickZones: View {
    let send: @MainActor ([String: Any]) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ClickZone(button: "left", send: send)
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
                .padding(.vertical, 10)
            ClickZone(button: "right", send: send)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
                .padding(.horizontal, 18)
        }
    }
}

/// クリックの場所の1つ。押している間だけ、ボタンを押した状態にする
private struct ClickZone: View {
    let button: String
    let send: @MainActor ([String: Any]) -> Void

    @State private var pressed = false
    @State private var cancelledPress = false
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        Rectangle()
            .fill(pressed ? Color.accentColor.opacity(0.28) : Color.white.opacity(0.025))
            .overlay {
                // 左右が分かるように、薄いアイコンを出す。押している間は、明るくして色を付ける
                Image(systemName: button == "left" ? "cursorarrow.click" : "contextualmenu.and.cursorarrow")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(pressed ? Color.accentColor : Color.white.opacity(0.28))
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.12), value: pressed)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed, !cancelledPress else { return }
                        pressed = true
                        haptics.impactOccurred()
                        send(["t": "button", "b": button, "d": "down"])
                    }
                    .onEnded { _ in
                        if cancelledPress { cancelledPress = false; return }
                        guard pressed else { return }
                        pressed = false
                        send(["t": "button", "b": button, "d": "up"])
                    }
            )
            .onReceive(NotificationCenter.default.publisher(for: .duoInputBoundary)) { _ in
                cancelledPress = cancelledPress || pressed
                if pressed {
                    pressed = false
                    send(["t": "button", "b": button, "d": "up"])
                }
            }
            .onDisappear {
                // 押したまま消えたときに、PCのボタンが押されたままにならないようにする
                guard pressed else { return }
                pressed = false
                send(["t": "button", "b": button, "d": "up"])
            }
            .accessibilityLabel(button == "left" ? "左クリック" : "右クリック")
            .accessibilityAddTraits(.isButton)
    }
}

/// タッチを受け取る UIView。見た目は持たない
private struct TrackpadSurface: UIViewRepresentable {
    let send: @MainActor ([String: Any]) -> Void
    /// 映像の大きさ。縦の動きを、横と同じ長さにそろえるのに使う
    var videoSize: CGSize = .zero

    func makeCoordinator() -> TrackpadCoordinator {
        TrackpadCoordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        context.coordinator.send = send
        context.coordinator.videoAspect = PointerMotion.aspect(width: Double(videoSize.width), height: Double(videoSize.height))
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.send = send
        context.coordinator.videoAspect = PointerMotion.aspect(width: Double(videoSize.width), height: Double(videoSize.height))
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: TrackpadCoordinator) {
        coordinator.releaseHeld()
    }
}

/// パッドの上のタッチを、マウス操作に変えて送る。動かし方は TouchInput のトラックパッドの方式に合わせる
@MainActor
final class TrackpadCoordinator: NSObject, UIGestureRecognizerDelegate {
    /// ピンチの使い方（設定）。video: 映像の拡大・縮小（iPhone の中だけ）、pc: PC に Ctrl+ホイールを送る
    static let pinchModeKey = "trackpadPinchMode"
    /// pc のとき、ホイール1目盛りにする、ピンチの変わり具合（1.12 倍ごと）
    private static let pinchStep: CGFloat = 1.12
    /// ピンチとして動き出す、ピンチの変わり具合（これより小さいうちは、スクロールとして扱う）
    private static let pinchStart: CGFloat = 0.06
    private static let vkControl = 0x11

    /// 映像の縦横の比（高さ÷幅）。縦の動きの割合を、横と同じ長さの動きになるよう直すのに使う
    var videoAspect: Double = PointerMotion.fallbackAspect
    /// 長押しでドラッグを始めるまでの時間（秒）
    static let dragHoldDuration: TimeInterval = 0.35

    var send: @MainActor ([String: Any]) -> Void = { _ in }

    private weak var view: UIView?
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    // 1本指の動き
    private var lastMoveTranslation = CGPoint.zero
    /// 指の動きをカーソルの動きにする。スペース長押しと同じ動き方にする（PointerMotion）
    private var motion = PointerMotion()
    // ドラッグ（長押ししてから動かす）
    private var dragging = false
    private var lastPressLocation = CGPoint.zero
    // 2本指のスクロール
    private var lastScrollTranslation = CGPoint.zero
    /// 映像を動かすときに、前に送った指の動きの合計
    private var lastPanTranslation = CGPoint.zero
    private var scrollSent = CGPoint.zero // 送り済みのホイール量（wheelSubdivisions 単位）
    private var inertia: Task<Void, Never>?
    private var scrollRecognizer: UIPanGestureRecognizer?
    private var pinchRecognizer: UIPinchGestureRecognizer?
    /// ピンチの途中か。動き出したあとは、2本指のスクロールを送らない
    private var pinching = false
    /// 前に反映した、ピンチの拡大率
    private var pinchApplied: CGFloat = 1
    /// pc のとき、Ctrl を押しているか（途中で消えたときに、離すため）
    private var controlDown = false

    func install(on view: UIView) {
        self.view = view
        NotificationCenter.default.addObserver(self, selector: #selector(cancelInputBoundary),
                                               name: .duoInputBoundary, object: nil)
        view.isMultipleTouchEnabled = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerTap.numberOfTouchesRequired = 2
        // 3本指でタップ＝カーソルを、見えている映像の真ん中に持ってくる（見失ったとき）
        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerTap.numberOfTouchesRequired = 3
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = Self.dragHoldDuration
        let move = UIPanGestureRecognizer(target: self, action: #selector(handleMove))
        move.minimumNumberOfTouches = 1
        move.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
        // スクロールとピンチは、同時に受け取ってから、動きの大きい方に決める
        scroll.delegate = self
        pinch.delegate = self
        scrollRecognizer = scroll
        pinchRecognizer = pinch

        for recognizer in [tap, twoFingerTap, threeFingerTap, longPress, move, scroll, pinch] {
            view.addGestureRecognizer(recognizer)
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        (gestureRecognizer === scrollRecognizer && other === pinchRecognizer)
            || (gestureRecognizer === pinchRecognizer && other === scrollRecognizer)
    }

    // MARK: - ピンチ

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            pinching = false
            pinchApplied = 1
        case .changed:
            if !pinching {
                guard abs(recognizer.scale - 1) > Self.pinchStart else { return }
                pinching = true
                stopInertia()
            }
            let mode = UserDefaults.standard.string(forKey: Self.pinchModeKey) ?? "video"
            let ratio = recognizer.scale / pinchApplied
            if mode == "pc" {
                // 1.12 倍ごとに、ホイール1目盛り。広げると拡大（上へ）、狭めると縮小（下へ）
                if ratio >= Self.pinchStep {
                    wheelWithControl(up: true)
                    pinchApplied = recognizer.scale
                } else if ratio <= 1 / Self.pinchStep {
                    wheelWithControl(up: false)
                    pinchApplied = recognizer.scale
                }
            } else {
                pinchApplied = recognizer.scale
                NotificationCenter.default.post(name: .duoZoomVideo, object: nil, userInfo: ["factor": ratio])
            }
        default:
            // 終わった・取り消された。Ctrl を押していれば、離す
            pinching = false
            releaseControl()
        }
    }

    /// Ctrl を押したまま、ホイールを1目盛り回す（PC のアプリの拡大・縮小）
    private func wheelWithControl(up: Bool) {
        if !controlDown {
            controlDown = true
            send(["t": "key", "vk": Self.vkControl, "d": "down"])
        }
        send(["t": "scroll", "dx": 0.0, "dy": up ? 1.0 : -1.0])
    }

    private func releaseControl() {
        guard controlDown else { return }
        controlDown = false
        send(["t": "key", "vk": Self.vkControl, "d": "up"])
    }

    /// 消えるときに、押したままのものを離す
    func releaseHeld() {
        stopInertia()
        if dragging { sendButton("left", down: false) }
        dragging = false
        releaseControl()
    }

    @objc private func cancelInputBoundary() {
        releaseHeld()
        for recognizer in view?.gestureRecognizers ?? [] where recognizer.isEnabled {
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
        pinching = false
        stopInertia()
    }

    // MARK: - タップと長押し

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        haptics.impactOccurred()
        click("left")
    }

    @objc private func handleThreeFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        haptics.impactOccurred()
        NotificationCenter.default.post(name: .duoCenterCursor, object: nil)
    }

    @objc private func handleTwoFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        haptics.impactOccurred()
        click("right")
    }

    /// 長押ししてから動かすと、左ボタンを押したまま動かす
    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        let location = recognizer.location(in: view)
        switch recognizer.state {
        case .began:
            haptics.impactOccurred()
            lastPressLocation = location
            motion.reset(at: ProcessInfo.processInfo.systemUptime)
            dragging = true
            sendButton("left", down: true)
        case .changed:
            guard dragging else { return }
            moveCursor(by: CGPoint(x: location.x - lastPressLocation.x, y: location.y - lastPressLocation.y))
            lastPressLocation = location
        case .ended, .cancelled, .failed:
            guard dragging else { return }
            dragging = false
            sendButton("left", down: false)
        default:
            break
        }
    }

    // MARK: - 1本指で動かす

    @objc private func handleMove(_ recognizer: UIPanGestureRecognizer) {
        let t = recognizer.translation(in: view)
        switch recognizer.state {
        case .began:
            stopInertia()
            lastMoveTranslation = .zero
            motion.reset(at: ProcessInfo.processInfo.systemUptime)
            fallthrough
        case .changed:
            moveCursor(by: CGPoint(x: t.x - lastMoveTranslation.x, y: t.y - lastMoveTranslation.y))
            lastMoveTranslation = t
        default:
            break
        }
    }

    /// カーソルを、指の動きの分だけ動かす。速いほど多めに動かす。速さの設定も掛ける
    private func moveCursor(by delta: CGPoint) {
        guard view != nil else { return }
        let speed = UserDefaults.standard.double(forKey: PointerMotion.speedKey)
        let step = motion.step(dx: Double(delta.x), dy: Double(delta.y),
                               time: ProcessInfo.processInfo.systemUptime,
                               speed: speed, aspect: videoAspect)
        guard step.dx != 0 || step.dy != 0 else { return }
        send(["t": "move_rel", "dx": step.dx, "dy": step.dy])
    }

    // MARK: - 2本指（スクロール）

    @objc private func handleScroll(_ recognizer: UIPanGestureRecognizer) {
        let t = recognizer.translation(in: view)
        switch recognizer.state {
        case .began:
            stopInertia()
            scrollSent = .zero
            lastScrollTranslation = .zero
            lastPanTranslation = .zero
        case .changed:
            lastScrollTranslation = t
            guard !pinching else { return }
            if VideoZoomState.isZoomed {
                // 映像を拡大しているときは、PC にスクロールを送らずに、映す位置を動かす（指に映像がついてくる）。
                // パッドは小さいので、パッドの幅に対する画面の幅の比で、動きを大きくする
                let padWidth = view?.bounds.width ?? 1
                let gain = min(max(UIScreen.main.bounds.width * 0.8 / max(padWidth, 1), 1), 6)
                let delta = CGPoint(x: (t.x - lastPanTranslation.x) * gain, y: (t.y - lastPanTranslation.y) * gain)
                lastPanTranslation = t
                NotificationCenter.default.post(name: .duoPanVideo, object: nil, userInfo: ["dx": delta.x, "dy": delta.y])
                return
            }
            scroll(total: t)
        case .ended:
            guard !pinching, !VideoZoomState.isZoomed else { return }
            startInertia(from: t, velocity: recognizer.velocity(in: view))
        default:
            break
        }
    }

    /// 指の動きの合計から、まだ送っていない分のホイールを送る（TouchInput.scroll と同じ計算）
    private func scroll(total t: CGPoint) {
        let scale = TouchInput.wheelSubdivisions / TouchInput.pointsPerWheelStep
        // iPhoneと同じ向きにする: 指を下に動かすと上へ、右に動かすと左へスクロールする
        let total = CGPoint(x: (-t.x * scale).rounded(.towardZero), y: (t.y * scale).rounded(.towardZero))
        let dx = total.x - scrollSent.x
        let dy = total.y - scrollSent.y
        guard dx != 0 || dy != 0 else { return }
        scrollSent = total
        send([
            "t": "scroll",
            "dx": Double(dx / TouchInput.wheelSubdivisions),
            "dy": Double(dy / TouchInput.wheelSubdivisions),
        ])
    }

    /// 指を離したあとも、だんだん遅くしながらスクロールを続ける（TouchInput.startInertia と同じ）
    private func startInertia(from translation: CGPoint, velocity: CGPoint) {
        guard hypot(velocity.x, velocity.y) > 300 else { return }
        inertia = Task { [weak self] in
            var t = translation
            var v = velocity
            let frame = 1.0 / 60
            while !Task.isCancelled, hypot(v.x, v.y) > 30 {
                try? await Task.sleep(for: .seconds(frame))
                guard let self, !Task.isCancelled else { return }
                t.x += v.x * frame
                t.y += v.y * frame
                self.scroll(total: t)
                v.x *= 0.93
                v.y *= 0.93
            }
        }
    }

    func stopInertia() {
        inertia?.cancel()
        inertia = nil
    }

    // MARK: - 送信

    private func click(_ button: String) {
        sendButton(button, down: true)
        sendButton(button, down: false)
    }

    /// 位置は付けない（今のカーソルの位置で押す）
    private func sendButton(_ button: String, down: Bool) {
        send(["t": "button", "b": button, "d": down ? "down" : "up"])
    }
}
