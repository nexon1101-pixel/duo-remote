import SwiftUI

/// 映像の上に重ねる部品の見た目をそろえる。
/// iOS 26 以降は Liquid Glass、それより前は、すりガラス（material）にする。
extension View {
    /// ガラスの背景。tint を渡すと、その色を薄く付ける
    @ViewBuilder
    func glass<S: Shape>(in shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(Self.makeGlass(tint: tint, interactive: interactive), in: shape)
        } else {
            self
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        if let tint { shape.fill(tint.opacity(0.35)) }
                    }
                }
                .overlay { shape.stroke(.white.opacity(0.15), lineWidth: 0.5) }
        }
    }

    @available(iOS 26.0, *)
    private static func makeGlass(tint: Color?, interactive: Bool) -> Glass {
        var glass = Glass.regular
        if let tint { glass = glass.tint(tint) }
        if interactive { glass = glass.interactive() }
        return glass
    }

    /// 丸いガラスのボタンにする（メニュー、閉じる、など）
    func glassCircle(size: CGFloat = 44) -> some View {
        self
            .font(.system(size: size * 0.4, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .glass(in: Circle(), interactive: true)
            .contentShape(Circle())
    }
}

/// ガラスのボタン。iOS 26 以降は .glass / .glassProminent、それより前は bordered にする
struct GlassButtonStyleModifier: ViewModifier {
    var prominent = false

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }
}

extension View {
    func glassButton(prominent: Bool = false) -> some View {
        modifier(GlassButtonStyleModifier(prominent: prominent))
    }
}

/// 遅れの数字の色。少ないほど緑
enum LatencyColor {
    static func color(ms: Int) -> Color {
        switch ms {
        case ..<60: .green
        case ..<150: .yellow
        default: .red
        }
    }
}

/// 画面の部品の大きさと間隔。ボタンの高さや間隔は、ここで決めて、どの画面でもそろえる
enum UIMetrics {
    /// 丸いボタン（右下のウィンドウ、トラックパッド、キーボード、右上の「…」）の高さ
    static let buttonHeight: CGFloat = 44
    /// 半開きの、下の画面の帯に置く、背の低いボタンの高さ
    static let compactButtonHeight: CGFloat = 44
    /// ボタンとボタンの間隔
    static let spacing: CGFloat = 10
    /// 画面の端からの余白
    static let edgePadding: CGFloat = 12
    /// フロートのキーボードとトラックパッドの、上の帯の高さ
    static let barHeight: CGFloat = 32
    /// 帯の中の、丸いボタンの絵の大きさと、押せる幅
    static let barIconSize: CGFloat = 26
    static let barIconHitWidth: CGFloat = 44
    /// 角の丸みは3種類にそろえる。板（キーボードやトラックパッドの背景、カード）は panelRadius、
    /// 小さいカード（ウィンドウの絵、お知らせ）は cardRadius、ボタンは Capsule にする
    static let panelRadius: CGFloat = 20
    static let cardRadius: CGFloat = 12
}

/// 帯の中の、小さい丸いボタン（閉じる、下部に固定、フロートにする）。見た目は小さく、押せる範囲は 44 以上にする
struct BarIconButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: UIMetrics.barIconSize, height: UIMetrics.barIconSize)
                .background(Color.white.opacity(0.15), in: Circle())
                .frame(width: UIMetrics.barIconHitWidth, height: UIMetrics.barHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

/// 関係するボタンを、1本のガラスの帯にまとめる（ウィンドウとモニター、音声とメニュー、入力の出し入れ、など）。
/// ボタンを1つずつ丸で囲むより、まとまりが見て分かり、帯の数も減る
struct BarGroup<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 3)
            .frame(height: UIMetrics.buttonHeight)
            .glass(in: Capsule())
    }
}

/// BarGroup の中のアイコン。選んでいる（出している）ときは、色を付けた下地を敷く
struct BarGroupIcon: ViewModifier {
    var active = false
    var enabled = true

    func body(content: Content) -> some View {
        content
            .font(.system(size: 17, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(active ? Color.accentColor : Color.white)
            .padding(.horizontal, 10)
            .frame(minWidth: 40, minHeight: 36)
            .background {
                if active { Capsule().fill(Color.accentColor.opacity(0.22)) }
            }
            .frame(minWidth: 44, minHeight: UIMetrics.buttonHeight)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.35)
    }
}

/// BarGroup の中の、文字つきのボタンの中身（半開き・縦持ちの下の段の帯）。
/// 何のボタンかが見て分かるよう、アイコンに短い文字を添える。選んでいるときは、色を付けた下地を敷く
struct BarGroupLabel: View {
    let title: String
    let systemImage: String
    var active = false
    var enabled = true

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .medium))
                .symbolRenderingMode(.hierarchical)
            Text(title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(active ? Color.accentColor : Color.white)
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .background {
            if active { Capsule().fill(Color.accentColor.opacity(0.22)) }
        }
        .frame(minHeight: UIMetrics.buttonHeight)
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.35)
    }
}
