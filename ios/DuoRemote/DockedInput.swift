import SwiftUI

/// 半開きの Duo の、下の画面（縦持ちのときは、映像の下の段）。アプリのキーボードとトラックパッドを置く。
/// 上の帯（半開きでは折り目の帯）に、文字つきのボタンを並べる。左は映すものと音・メニュー、右は入力面の出し入れと、配列（US / JIS）、IME。
///
/// 並べ方は、出している入力面で決める（DockArrangement）。
/// - パッドだけ: 左にパッド、右にアプリ別ショートカットと開いているウィンドウ
/// - キーボードだけ: 上（折り目の側）にキーボード、下にショートカットと開いているウィンドウ
/// - 両方: 上にキーボード、下の左にパッド、下の右にショートカット
struct DockedInput: View {
    @EnvironmentObject private var session: RemoteSession
    @AppStorage(OverlayKeyboard.layoutKey) private var layout = OverlayKeyboardLayout.us
    /// 表示状態は、縦持ちと半開きで別々に覚える（DockPanelKeys）
    @AppStorage private var showKeys: Bool
    @AppStorage private var showPad: Bool

    /// 映すもの（ウィンドウ、モニター）と、音声、「…」のメニュー
    let commonControls: AnyView
    /// アプリ別ショートカットのカード。PC が対応していないときは nil
    let shortcutCard: AnyView?
    /// ウィンドウの大きさを合わせる先（開いているウィンドウの一覧から映すときに使う）
    let fitSize: CGSize

    /// 半開きの折り目の帯の高さ。上の帯をこの高さで置き、折り目の曲がった所を空けない。帯がないときは 0
    let hingeHeight: CGFloat

    init(commonControls: AnyView, shortcutCard: AnyView?, keys: DockPanelKeys, fitSize: CGSize, hingeHeight: CGFloat = 0) {
        self.commonControls = commonControls
        self.shortcutCard = shortcutCard
        self.fitSize = fitSize
        self.hingeHeight = hingeHeight
        _showKeys = AppStorage(wrappedValue: false, keys.keys)
        _showPad = AppStorage(wrappedValue: true, keys.pad)
    }

    private static let spacing: CGFloat = 8
    private static let toolbarHeight: CGFloat = UIMetrics.compactButtonHeight
    /// キーボードの周りの余白（上下左右の 6 ずつ）
    private static let panelInset: CGFloat = 12
    /// キーボードの下に残す高さの下限（ポイント）。パッドや、ショートカットのカードが使える高さ
    private static let minLowerHeight: CGFloat = 150
    /// キーボードだけのとき、キーの縦を、自然な形から伸ばしてよい倍率
    private static let maxStretch: CGFloat = 1.3

    /// 上の帯の高さ。半開きでは折り目の帯に合わせる
    private var headerHeight: CGFloat { max(hingeHeight, Self.toolbarHeight) }

    var body: some View {
        VStack(spacing: Self.spacing) {
            toolbar
                .frame(height: headerHeight)
            GeometryReader { proxy in
                content(in: proxy.size)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            }
        }
        .animation(.spring(duration: 0.35), value: showKeys)
        .animation(.spring(duration: 0.35), value: showPad)
    }

    @ViewBuilder
    private func content(in size: CGSize) -> some View {
        // キーボードの、横幅1に対する高さ（自然な形）
        let ratio = OverlayKeyboard.keyAspect * CGFloat(layout.rows.count) / OverlayKeyboardLayout.rowWidth
        let side = CGFloat(DockArrangement.sideWidth(totalWidth: Double(size.width)))

        switch DockArrangement.resolve(keys: showKeys, pad: showPad) {
        case .padWithSide:
            HStack(spacing: Self.spacing) {
                pad
                VStack(spacing: Self.spacing) {
                    if let shortcutCard {
                        shortcutCard
                        DockWindowList(fitSize: fitSize)
                            .frame(height: min(max(size.height * 0.4, 120), 220))
                    } else {
                        DockWindowList(fitSize: fitSize)
                    }
                }
                .frame(width: side)
            }
        case .keysAboveCards:
            let split = DockArrangement.keyboardSplit(
                width: Double(size.width), height: Double(size.height), ratio: Double(ratio),
                inset: Double(Self.panelInset), spacing: Double(Self.spacing),
                minLower: Double(Self.minLowerHeight), stretch: Double(Self.maxStretch))
            VStack(spacing: Self.spacing) {
                keyboard(width: CGFloat(split.keysWidth), height: CGFloat(split.keysHeight))
                    .frame(maxWidth: .infinity)
                HStack(spacing: Self.spacing) {
                    if let shortcutCard {
                        shortcutCard
                        DockWindowList(fitSize: fitSize)
                            .frame(width: side)
                    } else {
                        DockWindowList(fitSize: fitSize)
                    }
                }
                .frame(height: CGFloat(split.lower))
            }
        case .keysAbovePad:
            let split = DockArrangement.keyboardSplit(
                width: Double(size.width), height: Double(size.height), ratio: Double(ratio),
                inset: Double(Self.panelInset), spacing: Double(Self.spacing),
                minLower: Double(Self.minLowerHeight))
            VStack(spacing: Self.spacing) {
                keyboard(width: CGFloat(split.keysWidth), height: CGFloat(split.keysHeight))
                    .frame(maxWidth: .infinity)
                HStack(spacing: Self.spacing) {
                    pad
                    if let shortcutCard {
                        shortcutCard
                            .frame(width: side)
                    }
                }
                .frame(height: CGFloat(split.lower))
            }
        case .hidden:
            EmptyView()
        }
    }

    /// トラックパッド。クリックの場所は、パッドの下の低い帯を、左と右に分ける（文字は出さない）
    private var pad: some View {
        TrackpadPad(send: session.send, zones: .bottomBand, videoSize: session.videoSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func keyboard(width: CGFloat, height: CGFloat) -> some View {
        OverlayKeysView(session: session, layout: layout)
            .frame(width: max(width, 1), height: max(height, 1))
            .padding(6)
            .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))
            .transition(.move(edge: .top).combined(with: .opacity))
    }

    /// 上の帯。幅が足りるときは、左右に分けて置く。足りないときは、横に送れるようにする
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                commonControls
                Spacer(minLength: 8)
                inputControls
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    commonControls
                    inputControls
                }
            }
        }
        .foregroundStyle(.white)
    }

    /// 入力面の出し入れ（パッド、キーボード）と、配列（US / JIS）、IME
    private var inputControls: some View {
        HStack(spacing: 8) {
            BarGroup {
                Button {
                    session.releaseInputBoundary()
                    showPad.toggle()
                } label: {
                    BarGroupLabel(title: "パッド", systemImage: "rectangle.and.hand.point.up.left", active: showPad)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showPad ? "トラックパッドを隠す" : "トラックパッドを表示")
                Button {
                    session.releaseInputBoundary()
                    // キーボードを開いてもパッドは残す。閉じて何も出ていなければ、パッドを出す
                    let next = DockPanels.toggledKeyboard(keys: showKeys, pad: showPad)
                    showKeys = next.keys
                    showPad = next.pad
                } label: {
                    BarGroupLabel(title: "キーボード", systemImage: "keyboard", active: showKeys)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showKeys ? "キーボードを隠す" : "キーボードを表示")
            }
            BarGroup {
                if showKeys {
                    // 今の配列を小さく出す。押すと、もう一方の配列に切り替える
                    Button {
                        session.releaseInputBoundary()
                        layout = layout == .us ? .jis : .us
                    } label: {
                        Text(layout.label)
                            .font(.caption.weight(.bold))
                            .modifier(BarGroupIcon())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("キーボードの配列。今は \(layout.label)。押すと切り替え")
                }
                Button {
                    session.toggleIME()
                } label: {
                    Text(session.imeOn == true ? "あ" : "A")
                        .font(.body.bold())
                        .modifier(BarGroupIcon(active: session.imeOn == true))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("日本語入力の切り替え")
            }
        }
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
