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
