import SwiftUI

/// 半開きの Duo の、下の画面。アプリのキーボードとトラックパッドを置く。
/// 上の帯のボタンで、キーボードとトラックパッドを、それぞれ出したりしまったりできる。「…」のメニューも、この帯に置く。
///
/// 並べ方は、下の画面の形で決める。
/// - 縦に余りがあるとき: ノートパソコンのように、キーボードを上に、トラックパッドを下に置く。トラックパッドは、残りの高さと横幅いっぱいまで広げる
/// - 縦が足りないとき: キーボードを左に、トラックパッドを右に置く。トラックパッドは、キーボードと同じ高さ
/// - 片方だけのとき: その1つを、できるだけ広くする
struct DockedInput: View {
    @EnvironmentObject private var session: RemoteSession
    @AppStorage(OverlayKeyboard.layoutKey) private var layout = OverlayKeyboardLayout.us
    /// 表示状態は、縦持ちと半開きで別々に覚える（DockPanelKeys）
    @AppStorage private var showKeys: Bool
    @AppStorage private var showPad: Bool

    /// 「…」のメニュー。上の画面の角に出すより、下の画面の帯にある方が、押しやすい
    let commonControls: AnyView
    let shortcutStrip: AnyView

    /// 半開きの折り目の帯の高さ。上の帯をこの高さで置き、折り目の曲がった所を空けない。帯がないときは 0
    let hingeHeight: CGFloat

    init(commonControls: AnyView, shortcutStrip: AnyView, keys: DockPanelKeys, hingeHeight: CGFloat = 0) {
        self.commonControls = commonControls
        self.shortcutStrip = shortcutStrip
        self.hingeHeight = hingeHeight
        _showKeys = AppStorage(wrappedValue: false, keys.keys)
        _showPad = AppStorage(wrappedValue: true, keys.pad)
    }

    /// 帯のボタンとショートカット帯を1列に並べる、下の画面の幅の下限（ポイント）。
    /// これより狭いときは、2列に分ける
    private static let oneRowWidth: CGFloat = 760

    private static let spacing: CGFloat = 8
    private static let toolbarHeight: CGFloat = UIMetrics.compactButtonHeight
    /// キーボードの周りの余白（上下左右の 6 ずつ）
    private static let panelInset: CGFloat = 12
    /// 縦に並べるとき、トラックパッドに残したい高さの下限（ポイント）
    private static let minPadHeight: CGFloat = 120
    /// 横に並べるとき、トラックパッドの幅の下限（ポイント）
    private static let minPadWidth: CGFloat = 140
    /// キーボードだけのとき、キーの縦を、自然な形から伸ばしてよい倍率
    private static let maxStretch: CGFloat = 1.3

    /// 上の帯の高さ。半開きでは折り目の帯に合わせる
    private var headerHeight: CGFloat { max(hingeHeight, Self.toolbarHeight) }

    var body: some View {
        GeometryReader { outer in
            VStack(spacing: 8) {
                if outer.size.width >= Self.oneRowWidth {
                    // 幅があるときは、帯とショートカットを1列にして、トラックパッドを広く取る
                    HStack(spacing: 8) {
                        toolbarItems
                            .fixedSize()
                        shortcutStrip
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: headerHeight)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                } else {
                    toolbar
                        .frame(height: headerHeight)
                    shortcutStrip
                }
                GeometryReader { proxy in
                    content(in: proxy.size)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                }
            }
        }
        .animation(.spring(duration: 0.35), value: showKeys)
        .animation(.spring(duration: 0.35), value: showPad)
    }

    @ViewBuilder
    private func content(in size: CGSize) -> some View {
        let inset = Self.panelInset
        // キーボードの、横幅1に対する高さ（自然な形）
        let ratio = OverlayKeyboard.keyAspect * CGFloat(layout.rows.count) / OverlayKeyboardLayout.rowWidth

        if showKeys && showPad {
            let keysWidth = max(size.width - inset, 1)
            let keysHeight = keysWidth * ratio
            let padHeight = size.height - keysHeight - inset - Self.spacing
            if padHeight >= Self.minPadHeight {
                // ノートパソコンのように、キーボードの下に、広いトラックパッド
                VStack(spacing: Self.spacing) {
                    keyboard(width: keysWidth, height: keysHeight)
                    TrackpadPad(send: session.send, zones: .sides)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                // 縦が足りないときは、横に並べる。トラックパッドは、キーボードと同じ高さ
                let limit = size.width - inset - Self.spacing - Self.minPadWidth
                let width = max(min(limit, (size.height - inset) / ratio), 1)
                let height = width * ratio
                HStack(spacing: Self.spacing) {
                    keyboard(width: width, height: height)
                    TrackpadPad(send: session.send, zones: .sides)
                        .frame(maxHeight: height + inset)
                }
            }
        } else if showKeys {
            let heightLimit = max(size.height - inset, 1)
            let width = max(min(size.width - inset, heightLimit / ratio), 1)
            let height = min(width * ratio * Self.maxStretch, heightLimit)
            keyboard(width: width, height: height)
                .frame(maxWidth: .infinity, alignment: .center)
        } else if showPad {
            TrackpadPad(send: session.send, zones: .sides)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func keyboard(width: CGFloat, height: CGFloat) -> some View {
        OverlayKeysView(session: session, layout: layout)
            .frame(width: width, height: height)
            .padding(6)
            .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))
            .transition(.move(edge: .leading).combined(with: .opacity))
    }

    /// 上の帯。キーボードとトラックパッドの出し入れ、IME の切り替え、メニュー、全部しまうボタン
    private var toolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            toolbarItems
        }
        .frame(height: Self.toolbarHeight)
        .font(.callout.weight(.semibold))
        .foregroundStyle(.white)
    }

    private var toolbarItems: some View {
        HStack(spacing: 8) {
            commonControls
            // 入力面の出し入れと、IME、全部しまうボタンを、1本の帯にまとめる
            BarGroup {
                toggle(systemImage: "keyboard", isOn: $showKeys, label: "キーボード")
                toggle(systemImage: "rectangle.and.hand.point.up.left", isOn: $showPad, label: "トラックパッド")
                Button {
                    session.toggleIME()
                } label: {
                    Text(session.imeOn == true ? "あ" : "A")
                        .font(.body.bold())
                        .modifier(BarGroupIcon(active: session.imeOn == true))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("日本語入力の切り替え")
                Button {
                    showKeys = false
                    showPad = false
                } label: {
                    Image(systemName: "chevron.down")
                        .modifier(BarGroupIcon())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("キーボードとトラックパッドを隠す")
            }
        }
    }

    private func toggle(systemImage: String, isOn: Binding<Bool>, label: String) -> some View {
        Button {
            session.releaseInputBoundary()
            if label == "キーボード" {
                // キーボードを開いてもパッドは残す。閉じて何も出ていなければ、パッドを出す
                let next = DockPanels.toggledKeyboard(keys: showKeys, pad: showPad)
                showKeys = next.keys
                showPad = next.pad
            } else {
                isOn.wrappedValue.toggle()
            }
        } label: {
            Image(systemName: systemImage)
                .modifier(BarGroupIcon(active: isOn.wrappedValue))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// 入力面をしまったときの復帰ボタン。普段使うトラックパッドを表示する。
struct DockedInputRestoreButton: View {
    @AppStorage private var showKeys: Bool
    @AppStorage private var showPad: Bool

    init(keys: DockPanelKeys) {
        _showKeys = AppStorage(wrappedValue: false, keys.keys)
        _showPad = AppStorage(wrappedValue: true, keys.pad)
    }

    var body: some View {
        Button {
            showKeys = false
            showPad = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "chevron.up")
                Image(systemName: "keyboard")
                Image(systemName: "rectangle.and.hand.point.up.left")
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glass(in: Capsule(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("キーボードとトラックパッドを表示")
    }
}
