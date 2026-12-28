import SwiftUI
import UIKit

/// The caller puts this in the variable strip, not in place of fixed layout controls.
@MainActor
struct AppShortcutStrip: View {
    @ObservedObject var session: RemoteSession
    var onEditingChange: (Bool) -> Void
    @AppStorage(AppShortcutProfiles.storageKey) private var data = Data()
    @State private var editing: ShortcutTarget?
    /// ボタンの見た目の高さ。押せる範囲は 44 にする
    private static let chipHeight: CGFloat = 36

    private func enabled(_ target: ShortcutTarget) -> Bool {
        session.shortcutTarget == target && target.permits(connected: session.state == .connected,
            viewer: session.isViewer, capturingWindow: session.viewMode == .window,
            selectedWindowID: session.currentWindow?.id)
    }

    /// nil のときは、横に1列に並べる（帯）。数を渡すと、その列数で縦に並べたカード（半開きの下の段の右の列など）にする
    var columns: Int? = nil

    var body: some View {
        Group {
            if let columns {
                card(columns: columns)
            } else {
                strip
            }
        }
        .sheet(item: $editing, onDismiss: { onEditingChange(false) }) { captured in
            AppShortcutEditor(target: captured) // Captured identity is never silently retargeted.
        }
        .onDisappear {
            if editing != nil { editing = nil; onEditingChange(false) }
        }
    }

    private func actions(for target: ShortcutTarget) -> [AppShortcutAction] {
        AppShortcutProfiles.load(data).actions(for: target.appID, fallback: Shortcut.presets(for: target))
    }

    private var strip: some View {
        HStack(spacing: 6) {
            if let target = session.shortcutTarget {
                let on = enabled(target)
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        Text(target.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .padding(.leading, 4)
                        ForEach(actions(for: target)) { item in
                            Button {
                                guard enabled(target), editing == nil else { return }
                                session.sendAppShortcut(item.chord, to: target)
                            } label: {
                                Label(item.title, systemImage: item.icon)
                                    .lineLimit(1)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .frame(height: Self.chipHeight)
                                    .glass(in: Capsule(), interactive: true)
                                    .contentShape(Capsule())
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .disabled(!on)
                            .opacity(on ? 1 : 0.4)
                        }
                    }.id(target) // Cancel outstanding taps if the foreground window changes.
                }.scrollIndicators(.hidden)
                editButton(target, on: on)
            } else {
                unavailable
            }
        }
        .frame(height: 44)
    }

    /// カードの形。上にアプリの名前と編集ボタン、その下にボタンを数列で並べる。入りきらないときは縦に送る
    private func card(columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = session.shortcutTarget {
                let on = enabled(target)
                HStack(spacing: 6) {
                    Text(target.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    editButton(target, on: on, size: 30)
                }
                .padding(.leading, 6)
                ScrollView(.vertical) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: max(columns, 1)), spacing: 6) {
                        ForEach(actions(for: target)) { item in
                            Button {
                                guard enabled(target), editing == nil else { return }
                                session.sendAppShortcut(item.chord, to: target)
                            } label: {
                                Label(item.title, systemImage: item.icon)
                                    .labelStyle(.titleAndIcon)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: UIMetrics.cardRadius, style: .continuous))
                                    .contentShape(RoundedRectangle(cornerRadius: UIMetrics.cardRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!on)
                            .opacity(on ? 1 : 0.4)
                        }
                    }
                    .id(target) // Cancel outstanding taps if the foreground window changes.
                }
                .scrollIndicators(.hidden)
            } else {
                unavailable
                Spacer(minLength: 0)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))
    }

    private func editButton(_ target: ShortcutTarget, on: Bool, size: CGFloat = 36) -> some View {
        Button {
            guard enabled(target) else { return }
            onEditingChange(true)
            editing = target
        } label: {
            Image(systemName: "slider.horizontal.3")
                .glassCircle(size: size)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("このアプリのショートカットを編集")
        .disabled(!on)
        .opacity(on ? 1 : 0.4)
    }

    private var unavailable: some View {
        Text("アプリ別ショートカットを利用できません")
            .font(.caption).foregroundStyle(.white.opacity(0.6)).frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
private struct AppShortcutEditor: View {
    let target: ShortcutTarget
    @AppStorage(AppShortcutProfiles.storageKey) private var data = Data()
    @Environment(\.dismiss) private var dismiss
    @State private var editors: [Draft] = []
    @State private var storageError = false
    @State private var confirmReset = false
    private struct Draft: Hashable {
        let action: AppShortcutAction?
    }

    private var actions: [AppShortcutAction] {
        AppShortcutProfiles.load(data).actions(for: target.appID, fallback: Shortcut.presets(for: target))
    }

    var body: some View {
        NavigationStack(path: $editors) {
            List {
                Section {
                    ForEach(actions) { action in
                        Button { editors.append(Draft(action: action)) } label: {
                            Label(action.title, systemImage: action.icon).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .swipeActions {
                            Button("削除", role: .destructive) { replace(actions.filter { $0.id != action.id }) }
                        }
                    }
                    Button("追加", systemImage: "plus") { editors.append(Draft(action: nil)) }
                        .disabled(actions.count >= AppShortcutProfiles.limit)
                } header: {
                    Text(target.label)
                } footer: {
                    Text("ここで押したキーはPCに送りません。登録内容はこのアプリにだけ保存します。")
                }
                Button("初期セットに戻す", role: .destructive) { confirmReset = true }
            }
            .navigationTitle("ショートカット")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } } }
            .navigationDestination(for: Draft.self) { draft in
                ShortcutRecorderForm(original: draft.action) { value in
                    var copy = actions
                    if let index = copy.firstIndex(where: { $0.id == value.id }) { copy[index] = value }
                    else { copy.append(value) }
                    if replace(copy), !editors.isEmpty { editors.removeLast() }
                }
            }
            .confirmationDialog("このアプリの変更を元に戻しますか？", isPresented: $confirmReset) {
                Button("初期セットに戻す", role: .destructive) {
                    var profiles = AppShortcutProfiles.load(data)
                    profiles.reset(target.appID)
                    save(profiles)
                }
            }
        }
        .alert("ショートカットを保存できませんでした", isPresented: $storageError) { Button("閉じる") {} }
    }

    @discardableResult private func replace(_ list: [AppShortcutAction]) -> Bool {
        var profiles = AppShortcutProfiles.load(data)
        guard profiles.set(list, for: target.appID) else { storageError = true; return false }
        return save(profiles)
    }

    @discardableResult private func save(_ profiles: AppShortcutProfiles) -> Bool {
        do { data = try profiles.encoded(); return true }
        catch { storageError = true; return false }
    }
}

private struct ShortcutChoice: Hashable, Identifiable {
    let sc: Int
    let label: String
    var id: Int { sc }

    static func list(_ layout: OverlayKeyboardLayout) -> [Self] {
        var keys: [Self] = []
        var seen = Set<Int>()
        func add(_ sc: Int, _ label: String) {
            guard ShortcutChord.isKey(sc), seen.insert(sc).inserted else { return }
            keys.append(Self(sc: sc, label: label.trimmingCharacters(in: .whitespaces).isEmpty ? "Space" : label))
        }
        for row in layout.rows {
            for item in row {
                if let sc = item.sc, item.modifier == nil, !item.ime { add(sc, item.label) }
                if let fn = item.fn { add(fn.sc, fn.label) }
            }
        }
        // Extra physical/numpad keys are valid even on the compact on-screen layout.
        for n in 1...24 {
            let sc = n <= 10 ? n + 0x3A : n <= 12 ? n + 0x4C : n == 24 ? 0x76 : n + 0x57
            add(sc, "F\(n)")
        }
        for (sc, label) in [(0xE048,"↑"),(0xE050,"↓"),(0xE04B,"←"),(0xE04D,"→"),(0xE053,"Delete"),
                            (0xE052,"Insert"),(0xE047,"Home"),(0xE04F,"End"),(0xE049,"Page Up"),
                            (0xE051,"Page Down"),(0xE01C,"テンキー Enter"),(0xE037,"Print Screen")] { add(sc, label) }
        return keys
    }

    static func title(_ chord: ShortcutChord, in keys: [Self]) -> String {
        let labels = chord.modifiers.compactMap { ShortcutChord.group(of: $0).map { ShortcutChord.modifierNames[$0] } }
        let key = keys.first { $0.sc == chord.key }?.label ?? String(format: "SC %04X", chord.key)
        return (labels + [key]).joined(separator: " + ")
    }
}

@MainActor
private struct ShortcutRecorderForm: View {
    let original: AppShortcutAction?
    let onSave: (AppShortcutAction) -> Void
    @Environment(\.scenePhase) private var phase
    @AppStorage(OverlayKeyboard.layoutKey) private var layout = OverlayKeyboardLayout.us
    @AppStorage(KeyCaptureView.commandAsControlKey) private var cmdAsCtrl = false
    @State private var name: String
    @State private var icon: String
    @State private var primary: Int
    @State private var mods: Set<Int>
    @State private var recordingID: UUID?
    private var listening: Bool { recordingID != nil }
    @State private var problem = ""
    @FocusState private var editingText: Bool
    private let icons = ["keyboard", "bolt", "magnifyingglass", "arrow.clockwise", "doc.on.doc",
                         "doc.on.clipboard", "square.and.arrow.down", "arrow.uturn.backward", "star", "folder",
                         "chevron.backward", "plus.square", "doc.text.magnifyingglass", "pencil"]

    init(original: AppShortcutAction?, onSave: @escaping (AppShortcutAction) -> Void) {
        self.original = original
        self.onSave = onSave
        _name = State(initialValue: original?.title ?? "")
        _icon = State(initialValue: original?.icon ?? "keyboard")
        _primary = State(initialValue: original?.chord.key ?? 0)
        _mods = State(initialValue: Set(original?.chord.modifiers ?? []))
    }

    private var choices: [ShortcutChoice] {
        var items = ShortcutChoice.list(layout)
        if primary != 0 && !items.contains(where: { $0.sc == primary }) {
            items.append(ShortcutChoice(sc: primary, label: String(format: "SC %04X", primary)))
        }
        return items
    }
    private var chord: ShortcutChord? { ShortcutChord(modifiers: Array(mods), key: primary) }

    var body: some View {
        Form {
            Section("キーの組み合わせ") {
                Text(chord.map { ShortcutChoice.title($0, in: choices) } ?? "未登録")
                    .font(.headline).accessibilityLabel("現在の組み合わせ")
                Button(listening ? "記録を中止" : "実際にキーを押して記録",
                       systemImage: listening ? "stop.circle" : "record.circle") {
                    editingText = false
                    problem = ""
                    recordingID = listening ? nil : UUID()
                }
                if let token = recordingID {
                    Text("修飾キーを押しながら、登録するキーを1つ押してください。")
                        .font(.footnote)
                        .background {
                            LocalShortcutCapture(commandAsCtrl: cmdAsCtrl, onCancel: {
                                guard recordingID == token else { return }
                                recordingID = nil
                                problem = "キーの記録を中断しました。もう一度記録できます。"
                            }) { captured in
                                guard recordingID == token else { return }
                                if let captured {
                                    primary = captured.key
                                    mods = Set(captured.modifiers)
                                    problem = ""
                                } else { problem = "この組み合わせは登録できません。" }
                                recordingID = nil
                            }.id(token).frame(width: 2, height: 2).accessibilityHidden(true)
                        }
                }
                if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            }
            Section {
                ForEach(0..<ShortcutChord.modifierGroups.count, id: \.self) { i in
                    let group = ShortcutChord.modifierGroups[i]
                    Toggle(ShortcutChord.modifierNames[i], isOn: Binding(get: {
                        !mods.isDisjoint(with: group)
                    }, set: { on in
                        mods.subtract(group)
                        if on { mods.insert(group[0]) }
                    }))
                }
                Picker("キー", selection: $primary) {
                    Text("選んでください").tag(0)
                    ForEach(choices) { Text($0.label).tag($0.sc) }
                }
                if primary != 0 && chord == nil { Text("この組み合わせは登録できません。").foregroundStyle(.red) }
            } header: { Text("手動で選ぶ") }
              footer: { Text("iPhoneで予約済みのキーや、外付けキーボードがない場合はこちら。") }
              .disabled(listening)
            Section("表示") {
                TextField("表示名（空欄ならキー名）", text: $name).focused($editingText)
                Picker("アイコン", selection: $icon) {
                    ForEach(icons.contains(icon) ? icons : [icon] + icons, id: \.self) { image in
                        Label(iconName(image), systemImage: image).tag(image)
                    }
                }
            }.disabled(listening)
        }
        .navigationTitle(original == nil ? "追加" : "編集")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    guard let chord else { return }
                    let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = cleaned.isEmpty ? ShortcutChoice.title(chord, in: choices) : cleaned
                    onSave(AppShortcutAction(id: original?.id ?? UUID().uuidString, title: title, icon: icon, chord: chord))
                }.disabled(listening || chord == nil || name.count > 48)
            }
        }
        .onChange(of: phase) { _, newValue in if newValue != .active { recordingID = nil } }
        .onDisappear { recordingID = nil }
    }

    private func iconName(_ id: String) -> String {
        ["keyboard":"キーボード","bolt":"稲妻","magnifyingglass":"検索","arrow.clockwise":"更新",
         "doc.on.doc":"コピー","doc.on.clipboard":"貼り付け","square.and.arrow.down":"保存",
         "arrow.uturn.backward":"元に戻す","star":"星","folder":"フォルダー",
         "chevron.backward":"戻る","plus.square":"追加","doc.text.magnifyingglass":"ファイル検索","pencil":"鉛筆"][id] ?? id
    }
}

/// A local-only responder, installed only after an explicit Record gesture. No socket or session here.
@MainActor
private struct LocalShortcutCapture: UIViewRepresentable {
    let commandAsCtrl: Bool
    let onCancel: () -> Void
    let onChord: (ShortcutChord?) -> Void

    func makeUIView(context: Context) -> KeySink {
        let view = KeySink()
        view.commandAsCtrl = commandAsCtrl
        view.onCancel = onCancel
        view.onChord = onChord
        return view
    }
    func updateUIView(_ ui: KeySink, context: Context) {
        ui.commandAsCtrl = commandAsCtrl
        ui.onCancel = onCancel
        ui.onChord = onChord
    }
    static func dismantleUIView(_ ui: KeySink, coordinator: ()) {
        ui.onCancel = nil
        ui.onChord = nil
        _ = ui.resignFirstResponder()
    }

    final class KeySink: UIView {
        var commandAsCtrl = false
        var onCancel: (() -> Void)?
        var onChord: ((ShortcutChord?) -> Void)?
        private var recording = ShortcutRecording()
        private var attached = false

        private func cancelRecording() {
            guard recording.cancel(), let onCancel else { return }
            // UIKit focus callbacks can occur during a SwiftUI update.
            DispatchQueue.main.async { onCancel() }
        }

        override var canBecomeFirstResponder: Bool { true }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                if attached { cancelRecording() }
                return
            }
            attached = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.onChord != nil else { return }
                if !self.isFirstResponder && !self.becomeFirstResponder() { self.cancelRecording() }
            }
        }
        override func resignFirstResponder() -> Bool {
            let didResign = super.resignFirstResponder()
            if didResign { cancelRecording() }
            return didResign
        }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let keys = presses.compactMap(\.key)
            guard !keys.isEmpty else { super.pressesBegan(presses, with: event); return }
            let samples = keys.map { key -> ShortcutRecording.Key in
                let hid = key.keyCode.rawValue
                let pairs: [(UIKeyModifierFlags, Int)] = [(.control, 0), (.shift, 1), (.alternate, 2), (.command, commandAsCtrl ? 0 : 3)]
                let flags = Set(pairs.compactMap { key.modifierFlags.contains($0.0) ? $0.1 : nil })
                return .init(hid: hid, scan: scan(hid), modifierFamilies: flags)
            }
            switch recording.begin(samples) {
            case .waiting: break
            case let .captured(value): onChord?(value)
            case .invalid: onChord?(nil)
            }
        }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { if let key = press.key { recording.end(hid: key.keyCode.rawValue) } }
            let others = presses.filter { $0.key == nil }
            if !others.isEmpty { super.pressesEnded(others, with: event) }
        }
        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.contains(where: { $0.key != nil }) { cancelRecording() }
            let others = presses.filter { $0.key == nil }
            if !others.isEmpty { super.pressesCancelled(others, with: event) }
        }
        private func scan(_ hid: Int) -> Int? {
            if commandAsCtrl {
                if hid == 0xE3 { return 0x1D }
                if hid == 0xE7 { return 0xE01D }
            }
            return KeyMap.scanCode(hid: hid)
        }
    }
}
