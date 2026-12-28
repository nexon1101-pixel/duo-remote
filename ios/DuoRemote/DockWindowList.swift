import SwiftUI

/// 半開き・縦持ちの下の段の右の列に置く、PC で開いているウィンドウの短い一覧。
/// 押すと、そのウィンドウを映す（ウィンドウの一覧の画面で選んだときと同じ）。
/// 今映しているものを先頭に、そのあとは最近映した順に並べるので、前のウィンドウへの切り替えにも使える
struct DockWindowList: View {
    @EnvironmentObject private var session: RemoteSession
    /// ウィンドウの大きさを合わせる先（映像を出している範囲のポイント数）
    let fitSize: CGSize

    /// 今映しているものを先頭に、最近映した順。映したことがないものは、PC の手前にある順
    private var ordered: [RemoteWindow] {
        let currentID = session.currentWindow?.id
        let rank = Dictionary(uniqueKeysWithValues: session.recentWindowIDs.enumerated().map { ($1, $0) })
        let rest = session.windows.enumerated()
            .filter { $0.element.id != currentID }
            .sorted { a, b in
                let ra = rank[a.element.id] ?? Int.max
                let rb = rank[b.element.id] ?? Int.max
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
        return session.windows.filter { $0.id == currentID } + rest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("開いているウィンドウ")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    session.requestWindows()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("ウィンドウの一覧を読み直す")
            }
            .padding(.leading, 6)
            if ordered.isEmpty {
                Text(session.isLoadingWindows ? "読み込み中" : "ウィンドウがありません")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.leading, 6)
                Spacer(minLength: 0)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        ForEach(ordered) { window in
                            row(window)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))
        .onAppear { session.requestWindows() }
        .onChange(of: session.currentWindow?.id) { _, _ in session.requestWindows() }
    }

    private func row(_ window: RemoteWindow) -> some View {
        let current = window.id == session.currentWindow?.id
        return Button {
            session.releaseInputBoundary()
            WindowPicker.open(window, session: session, fitSize: fitSize)
        } label: {
            HStack(spacing: 8) {
                Text(initial(of: window))
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.18)))
                Text(window.title.isEmpty ? window.app : window.title)
                    .font(.footnote.weight(current ? .semibold : .regular))
                    .foregroundStyle(.white.opacity(current ? 1 : 0.85))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 36)
            .background {
                if current { Capsule().fill(Color.white.opacity(0.14)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(current ? "\(window.title)（表示中）" : window.title)
    }

    private func initial(of window: RemoteWindow) -> String {
        var name = window.app
        if name.lowercased().hasSuffix(".exe") { name = String(name.dropLast(4)) }
        if name.isEmpty { name = window.title }
        return name.first.map { String($0).uppercased() } ?? "?"
    }
}
