import Foundation

/// 姿勢は配置だけを決める。ゲームモードや表示中のモニタ・窓は変えない。
enum DuoPosture: Equatable {
    case portrait, landscape, cover, tabletop

    static func resolve(closed: Bool, tabletop: Bool, width: CGFloat, height: CGFloat) -> Self {
        if closed { return .cover }
        if tabletop { return .tabletop }
        return width > height ? .landscape : .portrait
    }

    var supportsGameLayout: Bool { self != .cover }

    /// 内画面を縦に持つときの通常操作面の上端。映像サイズを基準にしないことで、
    /// ホストの自動フィット結果がまた画面の割り付けを変えてしまうのを避ける。
    func portraitSplit(width: CGFloat, height: CGFloat) -> CGFloat? {
        guard self == .portrait, width > 0, height > 0 else { return nil }
        return min(max(width * 9 / 16, height * 0.40), height * 0.60)
    }
}

extension DuoPosture {
    /// 映像を触ったら、下の操作バーを隠す姿勢（内画面の横持ちと外画面）。
    /// 縦持ちと半開きは、操作バーが映像の外（下の段）にあるので隠さない。
    var autoHidesControls: Bool { self == .landscape || self == .cover }

    /// 下の段の入力面（キーボードとトラックパッド）の表示状態を覚える場所。
    /// 縦持ちと半開きで別々に覚え、片方で隠しても、もう片方には影響しない。
    var dockPanelKeys: DockPanelKeys { self == .portrait ? .portrait : .tabletop }
}

/// 下の段の入力面の、表示状態を覚えるキーの組
struct DockPanelKeys: Equatable {
    let keys: String
    let pad: String

    /// 半開き用。前の版と同じキーを使い、今の表示状態を引き継ぐ
    static let tabletop = DockPanelKeys(keys: "dockShowKeysV2", pad: "dockShowPad")
    static let portrait = DockPanelKeys(keys: "dockShowKeysPortrait", pad: "dockShowPadPortrait")
}

/// 下の段の入力面の出し入れの決まり
enum DockPanels {
    /// キーボードのボタン。開くときはトラックパッドをそのまま残す（並べ方は面の大きさで決める）。
    /// 閉じたときにトラックパッドも出ていなければ、トラックパッドを出す（何もない面にしない）
    static func toggledKeyboard(keys: Bool, pad: Bool) -> (keys: Bool, pad: Bool) {
        let open = !keys
        return (open, open ? pad : true)
    }

    /// アプリのキーボードを選んだとき。キーボードを出し、トラックパッドは今のまま
    static func showingKeyboard(keys: Bool, pad: Bool) -> (keys: Bool, pad: Bool) {
        (true, pad)
    }
}

/// 半開き・縦持ちの下の段の並べ方（左右に分ける形）。
/// - パッドだけ: 左にパッド、右にショートカットと開いているウィンドウ
/// - キーボードだけ: 上にキーボード、下にショートカットと開いているウィンドウ
/// - 両方: 上にキーボード、下の左にパッド、下の右にショートカット
enum DockArrangement: Equatable {
    case padWithSide
    case keysAboveCards
    case keysAbovePad
    case hidden

    static func resolve(keys: Bool, pad: Bool) -> DockArrangement {
        switch (keys, pad) {
        case (true, true): .keysAbovePad
        case (true, false): .keysAboveCards
        case (false, true): .padWithSide
        case (false, false): .hidden
        }
    }

    /// 右の列（ショートカットと開いているウィンドウ）の幅。下の段の幅の 36% を、190〜260 に収める
    static func sideWidth(totalWidth: Double) -> Double {
        min(max(totalWidth * 0.36, 190), 260)
    }

    /// キーボードを上に置くときの大きさと、その下に残る高さ。
    /// キーボードは幅いっぱいを基本にし、下に minLower を残せないときは、幅を狭めて背を低くする（真ん中に置く）。
    /// - ratio: キーボードの、幅1に対する高さ
    /// - stretch: 下に余りがあるとき、キーの縦を伸ばしてよい倍率（キーボードだけのとき）
    static func keyboardSplit(width: Double, height: Double, ratio: Double, inset: Double,
                              spacing: Double, minLower: Double, stretch: Double = 1)
        -> (keysWidth: Double, keysHeight: Double, lower: Double) {
        guard width > inset, height > inset, ratio > 0 else { return (0, 0, max(height, 0)) }
        var keysWidth = width - inset
        var keysHeight = keysWidth * ratio
        let room = height - inset - spacing - minLower
        if keysHeight > room {
            keysHeight = max(room, 0)
            keysWidth = keysHeight / ratio
        } else if stretch > 1 {
            keysHeight = min(keysHeight * stretch, room)
        }
        return (keysWidth, keysHeight, max(height - keysHeight - inset - spacing, 0))
    }
}
