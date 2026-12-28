import GameController
import SwiftUI
import UIKit

public struct ContentView: View {
    public init() {}

    /// 採用箱（DuoBox）の中から使うときに渡される、ホームへ戻る操作。
    /// 渡されたときだけ、右上のメニューの先頭に「ホームへ戻る」が出る。接続は切れない。
    public var onExitToHome: (() -> Void)?

    @EnvironmentObject private var session: RemoteSession

    // 接続先は端末に覚えておく。トークンはキーチェーンにしまう
    @AppStorage("host") private var host = ""
    /// 外から（Tailscale）つなぐときのホスト。省略できる
    @AppStorage("hostRemote") private var hostRemote = ""
    /// 前回つながったホスト（0: 家、1: 外）。次は、こちらから試す
    @AppStorage("lastHostIndex") private var lastHostIndex = 0
    /// 前回つないだ PC（PC が変わったら、家と外の順をやり直す）
    @AppStorage("lastPCID") private var lastPCID = ""
    @AppStorage("port") private var port = "8765"
    @State private var token = ""


    @AppStorage("pointerMode") private var pointerMode = PointerMode.direct
    @AppStorage("coverPointerMode") private var coverPointerMode = PointerMode.trackpad
    @AppStorage(KeyCaptureView.commandAsControlKey) private var commandAsControl = false
    @AppStorage("quality") private var quality = VideoQuality.high
    @AppStorage("audioOn") private var audioOn = false
    @AppStorage("audioMix") private var audioMix = false
    @AppStorage("audioVolume") private var audioVolume = 1.0
    @AppStorage("muteLocal") private var muteLocal = false
    /// 画面の端の余白（ポイント）。Duo の角が丸く、映像の角が削れるときに、広げる
    @AppStorage("edgeMargin") private var edgeMargin = 0
    @AppStorage(RemoteSession.virtualScaleKey) private var virtualScale = 1.0
    @AppStorage("showLatency") private var showLatency = true
    @AppStorage(RemoteSession.useHEVCKey) private var useHEVC = true
    @AppStorage(RemoteSession.autoQualityKey) private var autoQuality = true
    /// トラックパッドのピンチ（video: 映像の拡大・縮小、pc: PC に Ctrl+ホイールを送る）
    @AppStorage(TrackpadCoordinator.pinchModeKey) private var trackpadPinch = "video"
    @AppStorage(KeyCaptureView.zenkakuKey) private var zenkakuAsIME = false
    /// 右下のボタンで出すキーボード（iPhoneのキーボードか、アプリのキーボード）
    @AppStorage("keyboardKind") private var keyboardKind = InputMode.overlay
    /// 重ねて出すトラックパッド（アプリのキーボードと同じく、動かせて、大きさを変えられる）
    @AppStorage("showFloatingTrackpad") private var showTrackpad = false
    @AppStorage(OverlayKeyboard.layoutKey) private var overlayLayout = OverlayKeyboardLayout.us
    @AppStorage(OverlayKeyboard.opacityKey) private var overlayOpacity = 0.8

    @Environment(\.scenePhase) private var scenePhase
    /// ノッチや Dynamic Island、ホームの線の分の余白。映像は端まで出すので、上に置くボタンはこの分だけ内側に寄せる
    @State private var safeInsets = EdgeInsets()

    @State private var showingWindows = false
    @State private var editingShortcuts = false
    @State private var showingMonitors = false
    @State private var showingSettings = false
    /// 確認中の電源の操作（shutdown、restart、sleep）
    @State private var pendingPower: String?
    /// 映像を拡大しているか（「拡大を戻す」のボタンを出すため）
    @State private var videoZoomed = false
    /// 写真・ファイルの選択画面を出すか、と、PC のクリップボードにも入れるか
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var sendToPCClipboard = false
    /// 画面全体の大きさ（ポイント。キーボードが出ていても変わらない）。ウィンドウの大きさを合わせるときに使う
    @State private var fullSize: CGSize = .zero
    @State private var refitTask: Task<Void, Never>?
    @State private var inputMode: InputMode = .touch
    /// 変えると、キーを受け取る部品が、もう一度入力を受け取る状態になる
    @State private var refocus = 0
    /// Duo の開き具合と、折り目の位置
    @State private var fold = FoldState()
    @AppStorage("dockWhenHalfOpen") private var dockWhenHalfOpen = true
    /// ゲームモード（上半分に映像、下半分に入力の板）
    @AppStorage("gameMode") private var gameMode = false
    @AppStorage("gameModePad") private var gameControllerPane = true
    @AppStorage(ControllerKind.storageKey) private var controllerKind = ControllerKind.simple
    /// 下の段の入力面の表示状態。縦持ちと半開きで別々に覚える（DockPanelKeys）
    @AppStorage(DockPanelKeys.tabletop.keys) private var tabletopShowKeys = false
    @AppStorage(DockPanelKeys.tabletop.pad) private var tabletopShowPad = true
    @AppStorage(DockPanelKeys.portrait.keys) private var portraitShowKeys = false
    @AppStorage(DockPanelKeys.portrait.pad) private var portraitShowPad = true
    /// 横持ちと外画面で、映像を触ったら下の操作バーを隠す
    @AppStorage(Self.autoHideControlsKey) private var autoHideControls = true
    static let autoHideControlsKey = "autoHideControls"
    /// 操作バーを隠しているか（隠したあとは、右下の小さいボタンで戻す）
    @State private var controlsHidden = false
    /// アプリのキーボードを、普通の iPhone のキーボードのように下に固定する
    @AppStorage(OverlayKeyboard.colorKeysKey) private var colorKeys = true
    /// キーボードを下部に固定するか（false ならフロート）
    @AppStorage(OverlayKeyboard.atBottomKey) private var keyboardAtBottom = false
    /// トラックパッドを下部に固定するか（false ならフロート）
    @AppStorage(OverlayKeyboard.padAtBottomKey) private var padAtBottom = false
    /// 前の版の、3つから選ぶ置き方の設定。一度だけ、2つの設定に引き継ぐ
    @AppStorage("overlayDockMode") private var legacyDockMode = ""

    /// 今の姿勢の、下の段のキーボードを出すか
    private var dockShowKeys: Bool {
        get { posture == .portrait ? portraitShowKeys : tabletopShowKeys }
        nonmutating set {
            if posture == .portrait { portraitShowKeys = newValue } else { tabletopShowKeys = newValue }
        }
    }

    /// 今の姿勢の、下の段のトラックパッドを出すか
    private var dockShowPad: Bool {
        get { posture == .portrait ? portraitShowPad : tabletopShowPad }
        nonmutating set {
            if posture == .portrait { portraitShowPad = newValue } else { tabletopShowPad = newValue }
        }
    }

    /// 下部に固定したキーボードを出すか
    private var bottomKeys: Bool { inputMode == .overlay && keyboardAtBottom }
    /// 下部に固定したトラックパッドを出すか
    private var bottomPad: Bool { showTrackpad && padAtBottom }
    /// 下部に固定したキーボードやトラックパッドの下に、映像を出さない（映像を、その上の範囲に収める）
    @AppStorage("videoAboveDock") private var videoAboveDock = false
    /// 下部に固定したキーボードとトラックパッドの高さ（出ていないときは 0）
    @State private var dockedBottomHeight: CGFloat = 0

    /// 前の版の「置き方」（free / keyboard / both）を、キーボードとトラックパッドの2つの設定に引き継ぐ
    private func migrateDockMode() {
        guard !legacyDockMode.isEmpty else { return }
        keyboardAtBottom = legacyDockMode != "free"
        padAtBottom = legacyDockMode == "both"
        if padAtBottom { showTrackpad = true }
        legacyDockMode = ""
    }

    public var body: some View {
        rootLifecycle
            .onChange(of: quality) { _, newValue in session.setQuality(newValue) }
            .onChange(of: edgeMargin) { _, _ in refitWindow() }
            .onChange(of: virtualScale) { _, _ in refitWindow() }
            .onReceive(NotificationCenter.default.publisher(for: .duoZoomChanged)) { note in
                videoZoomed = note.userInfo?["zoomed"] as? Bool ?? false
            }
            .onChange(of: audioOn) { _, _ in session.setAudio(audioOn, mixWithOthers: audioMix) }
            .onChange(of: audioMix) { _, _ in session.setAudio(audioOn, mixWithOthers: audioMix) }
            .onChange(of: audioVolume) { _, value in session.setAudioVolume(value) }
            .onChange(of: muteLocal) { _, value in session.setLocalMute(value) }
            .onChange(of: session.audioFailures) { _, _ in audioOn = false }
    }

    private var rootLifecycle: some View {
        rootScreen
            .onChange(of: session.state) { _, _ in
                updateIdleTimer()
                updatePhysicalController()
                controlsHidden = posture.autoHidesControls
            }
            .onChange(of: session.activeHost) { _, active in
                guard let active else { return }
                if active == host { lastHostIndex = 0 } else if active == hostRemote { lastHostIndex = 1 }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background: session.enterBackground()
                case .active:
                    session.setUIInputSuspended(inputBlocked)
                    session.becomeActive()
                    updatePhysicalController()
                case .inactive:
                    session.setUIInputSuspended(true)
                    updatePhysicalController()
                @unknown default: break
                }
            }
    }

    private var rootScreen: some View {
        ZStack {
            if session.isConnectedOrReconnecting {
                Color.black.ignoresSafeArea()
            } else {
                backdrop
            }
            if session.isConnectedOrReconnecting {
                connectedView
            } else {
                connectForm
            }
        }
        // つないでいる間は、iPhone の時計や電波の表示を隠す。映像の右上（タスクバーなど）に重ならないようにする
        .statusBarHidden(session.isConnectedOrReconnecting)
        .persistentSystemOverlays(session.isConnectedOrReconnecting ? .hidden : .automatic)
        .onAppear {
            loadToken()
            updateIdleTimer()
            migrateDockMode()
            session.setUIInputSuspended(inputBlocked || scenePhase != .active)
            updatePhysicalController()
        }
        .onDisappear {
            // DuoBoxのホームに戻っても接続は残る。隠れた入力面から送らない。
            session.setUIInputSuspended(true)
            PhysicalController.shared.configure(session: session, inUse: false)
        }
        // 本物のコントローラは、ゲームパッドで、PC が対応しているときだけ、PC に送る
        .onChange(of: controllerKind) { _, kind in
            session.releaseInputBoundary()
            if kind != .pad { session.sendPadOff() }
            updatePhysicalController()
        }
        // ゲームを明示的に終了したときだけ仮想デバイスを外す。
        // 外画面に閉じたり、ゲーム内でキーボードに一時切替したりしても外さない。
        .onChange(of: gameMode) { _, enabled in
            if !enabled {
                session.releaseInputBoundary()
                session.sendPadOff()
            }
            updatePhysicalController()
        }
        .onChange(of: session.padAvailable) { _, _ in updatePhysicalController() }
        .onChange(of: session.padState) { _, _ in updatePhysicalController() }
        // トラックパッドを下部に固定にしたときは、そのまま出す（出し入れは、トラックパッドのボタンで）
        .onChange(of: padAtBottom) { _, atBottom in
            if atBottom { showTrackpad = true }
        }
    }

    private func updatePhysicalController() {
        PhysicalController.shared.configure(
            session: session,
            inUse: activeGameMode && gameControllerPane && !inputBlocked && scenePhase == .active
                && controllerKind == .pad && session.padUsable && session.state == .connected
        )
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = session.isConnectedOrReconnecting
    }

    // 大きなSwiftUIの式を部品に分け、Xcodeでそれぞれを型検査できるようにする。
    private var connectedCanvas: some View {
        ZStack(alignment: .bottom) {
            remoteVideo
            dockOverlay
            latencyOverlay
            floatingInputs
            bottomControls
        }
    }

    private var remoteVideo: some View {
        VideoView(
            renderer: session.renderer,
            videoSize: session.videoSize,
            pointerMode: posture == .cover ? coverPointerMode : pointerMode,
            send: session.send
        )
        .padding(CGFloat(edgeMargin))
        .ignoresSafeArea() // キーボードの分も含めて、動かさない
        // 半開きのときは、折り目より上だけに映す。下部に固定したときは、設定によって、その上だけに映す
        .frame(height: videoAreaHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var dockOverlay: some View {
        if let fold = dockedFold {
            // 半開きでは、折り目の帯（曲がっている所）から始めて、上の帯のボタンをそこに置く
            dockedPanel
                .padding(.horizontal, 10 + max(safeInsets.leading, safeInsets.trailing))
                .padding(.top, hingeBand > 0 ? 0 : 8)
                .padding(.bottom, 8 + safeInsets.bottom)
                .frame(height: max(fullSize.height - (hingeBand > 0 ? fold.minY : fold.maxY), 0))
                .frame(maxHeight: .infinity, alignment: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if landscapeGameOverlay {
            GameModePanel(commonControls: AnyView(commonControls),
                          landscapeOverlay: true)
                .padding(.horizontal, 8 + max(safeInsets.leading, safeInsets.trailing))
                .padding(.top, safeInsets.top + 8)
                .padding(.bottom, safeInsets.bottom + 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var latencyOverlay: some View {
        // 遅れは、メニューの中に置くと、数字が変わるたびに、メニューのスクロールが戻る。画面に出し続ける
        if showLatency {
            HStack(spacing: 6) {
                LatencyBadge()
                if session.audioOn { AudioMeterBar(width: 44) }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(8)
                .padding(.top, safeInsets.top)
                .padding(.leading, safeInsets.leading)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var floatingInputs: some View {
        if showTrackpad && dockedFold == nil && !padAtBottom && !activeGameMode {
            OverlayTrackpad(session: session, onClose: { showTrackpad = false }, onDock: { padAtBottom = true })
                .padding(.top, safeInsets.top)
                .padding(.leading, safeInsets.leading)
                .padding(.trailing, safeInsets.trailing)
                .padding(.bottom, floatingBottomInset)
                .transition(.opacity)
        }

        if inputMode == .overlay && dockedFold == nil && !keyboardAtBottom && !activeGameMode {
            OverlayKeyboard(session: session, onClose: {
                if inputMode == .overlay { inputMode = .touch }
            }, onDock: {
                keyboardAtBottom = true
            })
            .padding(.top, safeInsets.top)
            .padding(.leading, safeInsets.leading)
            .padding(.trailing, safeInsets.trailing)
            .padding(.bottom, floatingBottomInset)
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 0) {
            if activeGameMode || dockedFold != nil {
                EmptyView()
            } else if hideControlsNow {
                showControlsButton
            } else {
                // どの姿勢でも同じ順の固定操作。外画面でもコントローラは出さない。
                // 横持ちで幅があるときは、ショートカット帯を同じ列に並べ、映像に重なる段を1つにする
                if landscapeShortcuts && fullSize.width >= Self.oneRowWidth {
                    HStack(spacing: 8) {
                        barItems
                            .fixedSize()
                        AppShortcutStrip(session: session, onEditingChange: shortcutEditing)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: UIMetrics.buttonHeight)
                    .padding(.horizontal, UIMetrics.edgePadding + max(safeInsets.leading, safeInsets.trailing))
                    .padding(.bottom, inputMode == .software || bottomKeys || bottomPad ? 0 : safeInsets.bottom)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        barItems
                    }
                    .frame(height: UIMetrics.buttonHeight)
                    .padding(.horizontal, UIMetrics.edgePadding + max(safeInsets.leading, safeInsets.trailing))
                    .padding(.bottom, inputMode == .software || bottomKeys || bottomPad ? 0 : safeInsets.bottom)
                    if landscapeShortcuts {
                        AppShortcutStrip(session: session, onEditingChange: shortcutEditing)
                            .padding(.horizontal, 12 + max(safeInsets.leading, safeInsets.trailing))
                    }
                }
                if inputMode == .software && !editingShortcuts {
                    SoftwareInputBar(refocus: refocus) {
                        // キーボードが閉じられたら、タッチだけに戻す
                        if inputMode == .software { inputMode = .touch }
                    }
                }
                if bottomKeys || bottomPad {
                    BottomKeyboard(
                        session: session,
                        showKeys: bottomKeys,
                        showPad: bottomPad,
                        padHeight: min(max(fullSize.height * 0.18, 110), 170),
                        maxKeysHeight: fullSize.height * (bottomPad ? 0.35 : 0.45),
                        bottomInset: safeInsets.bottom,
                        onUndock: { keyboardAtBottom = false },
                        onUndockPad: { padAtBottom = false }
                    )
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: DockHeightKey.self, value: proxy.size.height)
                        }
                    }
                    .transition(.move(edge: .bottom))
                }
            }
        }
        .animation(.spring(duration: 0.35), value: inputMode)
        .animation(.spring(duration: 0.35), value: keyboardAtBottom)
        .animation(.spring(duration: 0.35), value: bottomPad)
        .animation(.spring(duration: 0.3), value: hideControlsNow)
    }

    /// 横持ちの操作バーで、ショートカット帯を1列に並べる幅の下限（ポイント）
    private static let oneRowWidth: CGFloat = 700

    private var landscapeShortcuts: Bool {
        posture == .landscape && session.supportsAppShortcuts
    }

    /// 操作バーの中身。どの姿勢でも同じ順
    private var barItems: some View {
        HStack(spacing: 8) {
            commonControls
            if inputMode != .software && normalDockEdge != nil && !dockShowKeys && !dockShowPad {
                DockedInputRestoreButton(keys: posture.dockPanelKeys)
            } else {
                inputToggles
            }
        }
    }

    /// 操作バーを隠してよい場面か。横持ちと外画面で、文字入力や下部に固定した入力面を使っていないとき
    private var canAutoHideControls: Bool {
        autoHideControls && posture.autoHidesControls && !activeGameMode && dockedFold == nil
            && inputMode != .software && !bottomKeys && !bottomPad && session.state == .connected
    }

    private var hideControlsNow: Bool { controlsHidden && canAutoHideControls }

    /// 操作バーをたたんでいるときの、開くボタン。左下の角に小さく置き、映像をなるべく隠さない
    private var showControlsButton: some View {
        Button {
            controlsHidden = false
        } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .glass(in: Circle(), interactive: true)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("操作バーを表示")
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, UIMetrics.edgePadding + safeInsets.leading)
        .padding(.bottom, max(safeInsets.bottom, 6))
        .transition(.scale(scale: 0.6, anchor: .bottomLeading).combined(with: .opacity))
    }

    private var measuredCanvas: some View {
        connectedCanvas
        // 画面の端までは使う。キーボードが出たときだけ、入力の欄がその上に上がる
        .ignoresSafeArea(.container)
        .background {
            FoldWatcher(state: $fold)
                .ignoresSafeArea()
        }
        .animation(.spring(duration: 0.4), value: dockedFold)
        .animation(.spring(duration: 0.35), value: videoAreaHeight)
        .onChange(of: dockedFold) { _, _ in session.releaseInputBoundary(); refitWindow() }
        .onChange(of: videoAreaHeight) { _, _ in refitWindow() }
        .onChange(of: posture) { _, newPosture in
            session.releaseInputBoundary()
            updatePhysicalController()
            // 横持ちと外画面は、たたんだ形から始める（映像を広く見せる）
            controlsHidden = newPosture.autoHidesControls
        }
        .onReceive(NotificationCenter.default.publisher(for: .duoVideoTouched)) { _ in
            if canAutoHideControls && !controlsHidden { controlsHidden = true }
        }
        .onChange(of: activeGameMode) { _, _ in session.releaseInputBoundary(); updatePhysicalController() }
        .onChange(of: gameControllerPane) { _, _ in session.releaseInputBoundary(); updatePhysicalController() }
    }

    private var inputBoundaries: some View {
        measuredCanvas
        .onChange(of: dockShowKeys) { _, _ in session.releaseInputBoundary() }
        .onChange(of: dockShowPad) { _, _ in session.releaseInputBoundary() }
        .onChange(of: showTrackpad) { _, _ in session.releaseInputBoundary() }
        .onChange(of: padAtBottom) { _, _ in session.releaseInputBoundary() }
        .onChange(of: keyboardAtBottom) { _, _ in session.releaseInputBoundary() }
        .onChange(of: pointerMode) { _, _ in session.releaseInputBoundary() }
        .onChange(of: coverPointerMode) { _, _ in session.releaseInputBoundary() }
        .onChange(of: inputBlocked) { _, blocked in
            session.setUIInputSuspended(blocked || scenePhase != .active)
            updatePhysicalController()
            refocus += 1
        }
        .onPreferenceChange(DockHeightKey.self) { dockedBottomHeight = $0 }
    }

    private var measuredInputs: some View {
        inputBoundaries
        .background {
            HardwareKeyView(
                isActive: inputMode == .hardware && !inputBlocked,
                refocus: refocus,
                session: session
            )
            .frame(width: 0, height: 0)
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        fullSize = proxy.size
                        safeInsets = proxy.safeAreaInsets
                    }
                    .onChange(of: proxy.size) { _, size in
                        session.releaseInputBoundary()
                        fullSize = size
                        refitWindow()
                    }
                    .onChange(of: proxy.safeAreaInsets) { _, insets in safeInsets = insets }
            }
            .ignoresSafeArea()
        }
    }

    private var statusCanvas: some View {
        measuredInputs
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let notice = session.notice {
                    Label(notice, systemImage: "info.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glass(in: Capsule())
                        .padding(.horizontal, 64)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if session.isViewer {
                    // 視聴のあいだ出しっぱなし。ここから操作を引き継げる
                    HStack(spacing: 12) {
                        Label("視聴モード", systemImage: "eye.fill")
                            .font(.callout.weight(.medium))
                        Button("操作する") { session.requestTakeover() }
                            .font(.callout.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glass(in: Capsule())
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, 8 + safeInsets.top)
        }
        .overlay {
            if session.state == .reconnecting {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text("再接続中…")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Button("キャンセル") { session.disconnect() }
                        .glassButton()
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.35), value: session.notice)
        .animation(.spring(duration: 0.35), value: session.isViewer)
        .animation(.spring(duration: 0.35), value: session.state)
    }

    private var presentedCanvas: some View {
        statusCanvas
        .sheet(isPresented: windowSheet, onDismiss: { refocus += 1 }) {
            WindowPicker(fitSize: fitSize)
        }
        .sheet(isPresented: $showingMonitors, onDismiss: { refocus += 1 }) {
            MonitorPicker()
        }
        .sheet(isPresented: $showingSettings, onDismiss: { refocus += 1 }) {
            SettingsView(
                qualityChoice: qualityChoice, autoChoice: Self.autoChoice, info: settingsInfo,
                virtualAspect: fitSize.height > 0 ? Double(fitSize.width / fitSize.height) : 0
            )
        }
    }

    private var powerCanvas: some View {
        presentedCanvas
            .confirmationDialog(
            powerTitle,
            isPresented: Binding(get: { pendingPower != nil }, set: { if !$0 { pendingPower = nil } }),
            titleVisibility: .visible
        ) {
            powerActions
        } message: {
            powerWarning
        }
    }

    @ViewBuilder
    private var powerActions: some View {
        if let action = pendingPower {
            Button(powerLabel(action)) { session.power(action) }
            if action != "sleep" {
                Button("強制的に\(powerLabel(action))", role: .destructive) {
                    session.power(action, force: true)
                }
            }
        }
        Button("キャンセル", role: .cancel) {}
    }

    @ViewBuilder
    private var powerWarning: some View {
        if pendingPower != nil && pendingPower != "sleep" {
            Text("保存していない作業があると、アプリが止めることがあります。強制的に実行すると、保存していない内容は失われます。")
        }
    }

    private var connectedView: some View {
        powerCanvas
        .fileSendPickers(
            photosShown: $showingPhotoPicker,
            filesShown: $showingFileImporter,
            toClipboard: sendToPCClipboard
        )
        .onAppear {
            controlsHidden = posture.autoHidesControls
            inputMode = GCKeyboard.coalesced != nil ? .hardware : .touch
            session.setUIInputSuspended(inputBlocked || scenePhase != .active)
        }
        .onChange(of: inputMode) { _, mode in
            session.releaseInputBoundary()
            // メニューで選んだキーボードを、右下のボタンで出すものにする
            if mode == .software || mode == .overlay { keyboardKind = mode }
            if mode == .overlay && normalDockEdge != nil && !activeGameMode {
                let next = DockPanels.showingKeyboard(keys: dockShowKeys, pad: dockShowPad)
                dockShowKeys = next.keys
                dockShowPad = next.pad
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
            inputMode = .hardware
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
            if inputMode == .hardware { inputMode = .touch }
        }
    }

    private func powerLabel(_ action: String) -> String {
        switch action {
        case "sleep": return "スリープ"
        case "restart": return "再起動"
        default: return "シャットダウン"
        }
    }

    private var powerTitle: String {
        guard let action = pendingPower else { return "" }
        return "PC を\(powerLabel(action))しますか？"
    }

    /// 映像を出している範囲の大きさ（余白を除く）。ウィンドウや仮想画面の大きさを、これに合わせる
    private var fitSize: CGSize {
        let margin = CGFloat(edgeMargin) * 2
        // 半開きのときは、折り目より上の大きさに合わせる。下部に固定したときも、設定によって、その上の大きさに合わせる
        let height = videoAreaHeight ?? fullSize.height
        return CGSize(width: max(fullSize.width - margin, 1), height: max(height - margin, 1))
    }

    /// フロートのキーボードやトラックパッドを動かせる範囲の、下の余白。下部に固定したものがあるときは、
    /// その上までにして、固定したものの裏に入って、触れなくならないようにする
    private var floatingBottomInset: CGFloat {
        dockedBottomHeight > 0 ? dockedBottomHeight : safeInsets.bottom
    }

    /// 映像を出す範囲の高さ。画面いっぱいなら nil。半開きなら折り目より上、下部に固定していて、
    /// 設定がオンなら、固定した部分より上
    private var videoAreaHeight: CGFloat? {
        if let fold = dockedFold { return fold.minY }
        if inputMode == .software, !activeGameMode, let edge = normalDockEdge { return edge.minY }
        guard videoAboveDock, !activeGameMode, normalDockEdge == nil, bottomKeys || bottomPad, dockedBottomHeight > 0 else {
            return nil
        }
        return max(fullSize.height - dockedBottomHeight, 1)
    }

    private var posture: DuoPosture {
        .resolve(closed: fold.posture == .closed, tabletop: fold.isTabletop,
                 width: fullSize.width, height: fullSize.height)
    }

    /// 外画面ではゲーム配置を表示しない。内画面へ戻れば選んでいたモードのまま。
    private var activeGameMode: Bool { gameMode && posture.supportsGameLayout }
    private var landscapeGameOverlay: Bool { activeGameMode && gameControllerPane && posture == .landscape }

    private var inputBlocked: Bool {
        session.state != .connected || session.isViewer
            || showingWindows || showingMonitors || showingSettings || editingShortcuts
            || showingPhotoPicker || showingFileImporter || pendingPower != nil
    }

    /// 半開きは実際の折り目を使用し、縦持ちは画面幅に合う安定した上段を設ける。
    private var normalDockEdge: CGRect? {
        if posture == .tabletop, dockWhenHalfOpen, let rect = fold.fold, rect.minY > 0 { return rect }
        if let top = posture.portraitSplit(width: fullSize.width, height: fullSize.height) {
            return CGRect(x: 0, y: top, width: fullSize.width, height: 0)
        }
        return nil
    }

    /// 一覧が開いているときも上画面を残す。閉じれば従来選択していた操作面へ戻る。
    private var inlinePickerEdge: CGRect? {
        if posture == .tabletop, let rect = fold.fold, rect.minY > 0 { return rect }
        return normalDockEdge
    }

    private var inlineWindowPicker: Bool {
        showingWindows && inlinePickerEdge != nil
    }

    private var windowSheet: Binding<Bool> {
        Binding(get: { showingWindows && !inlineWindowPicker },
                set: { visible in if visible || !inlineWindowPicker { showingWindows = visible } })
    }

    private var dockedFold: CGRect? {
        if inlineWindowPicker { return inlinePickerEdge }
        if activeGameMode {
            if landscapeGameOverlay { return nil }
            if posture == .tabletop, let rect = fold.fold, rect.minY > 0 { return rect }
            guard fullSize.height > 0 else { return nil }
            return CGRect(x: 0, y: fullSize.height / 2, width: fullSize.width, height: 0)
        }
        guard inputMode != .software, dockShowKeys || dockShowPad else { return nil }
        return normalDockEdge
    }

    /// 半開きの折り目の帯の高さ。下の画面の上の帯を、ここに置く。帯がないとき（縦持ちなど）は 0
    private var hingeBand: CGFloat {
        guard posture == .tabletop, !inlineWindowPicker, let fold = dockedFold, fold.height > 0 else { return 0 }
        return fold.height
    }

    @ViewBuilder
    private var dockedPanel: some View {
        if inlineWindowPicker {
            WindowPicker(fitSize: fitSize, onClose: { showingWindows = false })
                .clipShape(RoundedRectangle(cornerRadius: UIMetrics.panelRadius))
        } else if activeGameMode {
            GameModePanel(commonControls: AnyView(commonControls), landscapeOverlay: false, hingeHeight: hingeBand)
        } else {
            DockedInput(commonControls: AnyView(labeledCommonControls),
                        shortcutCard: session.supportsAppShortcuts
                            ? AnyView(AppShortcutStrip(session: session, onEditingChange: shortcutEditing, columns: 2))
                            : nil,
                        keys: posture.dockPanelKeys, fitSize: fitSize, hingeHeight: hingeBand)
            // 縦持ちと半開きで覚える場所が違うので、姿勢が変わったら作り直す
            .id(posture.dockPanelKeys.keys)
        }
    }

    private func shortcutEditing(_ editing: Bool) {
        editingShortcuts = editing
        session.setUIInputSuspended(inputBlocked || scenePhase != .active)
        updatePhysicalController()
    }

    /// この端末の、いまの画面の大きさ（実機が報告する値）。折りたたみの開閉や回転で変わる
    private var screenDescription: String {
        _ = fullSize // 大きさが変わったら、作り直す
        let screen = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen }.first
        guard let screen else { return "画面: 不明" }
        let pt = screen.bounds.size
        let px = screen.nativeBounds.size
        return "画面: \(Int(pt.width))×\(Int(pt.height))pt（\(Int(px.width))×\(Int(px.height))px、\(String(format: "%.2f", screen.nativeScale))倍）"
    }

    /// 回したり、Duoを閉じたり開いたりして画面の大きさが変わったら、ウィンドウの大きさを合わせ直す。
    /// 変わっている途中で何度も送らないよう、少し待ってから送る
    private func refitWindow() {
        refitTask?.cancel()
        refitTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            session.refreshDisplay(fit: fitSize)
        }
    }

    /// 固定操作は常に同じ順。アプリ連動の列とは分け、前面が変わっても位置を動かさない。
    /// 映すもの（ウィンドウ、前のウィンドウ、モニター）と、音声とメニューを、それぞれ1本の帯にまとめる
    private var commonControls: some View {
        HStack(spacing: 8) {
            BarGroup {
                Button {
                    openWindows()
                } label: {
                    Image(systemName: "macwindow.on.rectangle")
                        .modifier(BarGroupIcon(active: session.viewMode == .window || session.viewMode == .desktop))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("ウィンドウを選択")
                Button {
                    if let previous = session.previousWindow {
                        WindowPicker.open(previous, session: session, fitSize: fitSize)
                    }
                } label: {
                    Image(systemName: "arrow.triangle.swap")
                        .modifier(BarGroupIcon(enabled: canSwapWindow))
                }
                .buttonStyle(.plain)
                .disabled(!canSwapWindow)
                .accessibilityLabel("前のウィンドウに切り替え")
                Button {
                    session.releaseInputBoundary()
                    session.requestMonitors()
                    showingMonitors = true
                } label: {
                    Image(systemName: "display.2")
                        .modifier(BarGroupIcon(active: session.viewMode == .monitor))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("モニターを選択")
            }
            BarGroup {
                Button {
                    audioOn.toggle()
                } label: {
                    Image(systemName: session.audioOn ? "speaker.wave.2.fill" : "speaker.slash")
                        .modifier(BarGroupIcon(active: session.audioOn))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.audioOn ? "PC の音声を停止" : "PC の音声を再生")
                menu(compact: true)
            }
        }
    }

    /// 半開き・縦持ちの下の段の帯に置く、文字つきの固定操作。
    /// 前のウィンドウへの切り替えは、下の段の「開いているウィンドウ」の一覧から選べるので、ここには置かない
    private var labeledCommonControls: some View {
        HStack(spacing: 8) {
            BarGroup {
                Button {
                    openWindows()
                } label: {
                    BarGroupLabel(title: "ウィンドウ", systemImage: "macwindow.on.rectangle",
                                  active: session.viewMode == .window || session.viewMode == .desktop)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("ウィンドウを選択")
                Button {
                    session.releaseInputBoundary()
                    session.requestMonitors()
                    showingMonitors = true
                } label: {
                    BarGroupLabel(title: "画面", systemImage: "display.2", active: session.viewMode == .monitor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("モニターを選択")
            }
            BarGroup {
                Button {
                    audioOn.toggle()
                } label: {
                    BarGroupLabel(title: "音", systemImage: session.audioOn ? "speaker.wave.2.fill" : "speaker.slash",
                                  active: session.audioOn)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.audioOn ? "PC の音声を停止" : "PC の音声を再生")
                menu(compact: true, labeled: true)
            }
        }
    }

    private var canSwapWindow: Bool {
        session.previousWindow != nil && session.previousWindow?.id != session.currentWindow?.id
    }

    private func openWindows() {
        session.setUIInputSuspended(true)
        session.requestWindows()
        showingWindows = true
    }

    /// 入力面の出し入れ。トラックパッドとキーボードを1本の帯にまとめる。
    /// キーボードは、触る方式（タッチ）のときも、キーボードの絵で出す
    private var inputToggles: some View {
        BarGroup {
            Button {
                showTrackpad.toggle()
            } label: {
                Image(systemName: "rectangle.and.hand.point.up.left")
                    .modifier(BarGroupIcon(active: showTrackpad))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showTrackpad ? "トラックパッドを隠す" : "トラックパッドを表示")
            Button {
                switch inputMode {
                case .software, .overlay: inputMode = .touch
                default: inputMode = keyboardKind == .software ? .software : .overlay
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                    if inputMode != .touch, let on = session.imeOn {
                        Text(on ? "あ" : "A")
                            .font(.caption.bold())
                            .frame(width: 20, height: 20)
                            .background(on ? Color.accentColor : Color.white.opacity(0.2), in: Circle())
                            .foregroundStyle(.white)
                    }
                }
                .modifier(BarGroupIcon(active: inputMode == .software || inputMode == .overlay))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(inputMode == .software || inputMode == .overlay ? "キーボードを隠す" : "キーボードを表示")
        }
    }

    private static let autoChoice = "auto"

    /// 画質の選び方。自動か、高・中・低の固定か。選んだ画質は、自動のときの上限にもなる
    private var qualityChoice: Binding<String> {
        Binding(
            get: { autoQuality ? Self.autoChoice : quality.rawValue },
            set: { choice in
                let auto = choice == Self.autoChoice
                let changedAuto = auto != autoQuality
                autoQuality = auto
                if let q = VideoQuality(rawValue: choice), q != quality {
                    quality = q // onChange が、つなぎ直して反映する
                } else if changedAuto {
                    session.setQuality(quality, force: true)
                }
            }
        )
    }

    /// 設定の画面に出す、今の状態
    private var settingsInfo: [(label: String, value: String)] {
        var rows: [(label: String, value: String)] = []
        if let window = session.currentWindow {
            rows.append(("表示中", window.title))
        } else if session.viewMode == .desktop {
            rows.append(("表示中", "仮想画面"))
        } else if session.viewMode == .monitor, let monitor = session.currentMonitor {
            rows.append(("表示中", monitor.name))
        }
        if let active = session.activeHost {
            rows.append(("接続先", hostDescription(active)))
        }
        rows.append(("画面", screenDescription.replacingOccurrences(of: "画面: ", with: "")))
        rows.append(("通信", session.transportName))
        if session.videoSize.width > 0 {
            rows.append(("映像の大きさ", "\(Int(session.videoSize.width))×\(Int(session.videoSize.height))"))
        }
        rows.append(("映像", (session.codec == "hevc" ? "H.265" : "H.264")
                     + (session.autoLevel.map { "（自動: \($0.shortLabel)）" } ?? "")))
        return rows
    }

    /// 右上の「…」のメニュー。よく使うものだけを置く。設定は、専用の画面（SettingsView）に分けた。
    /// compact のときは、半開きの下の画面の帯に置く、小さな丸いボタンにする
    private func menu(compact: Bool = false, labeled: Bool = false) -> some View {
        Menu {
            if let onExitToHome {
                Button("ホームへ戻る", systemImage: "house") {
                    session.setUIInputSuspended(true)
                    PhysicalController.shared.configure(session: session, inUse: false)
                    onExitToHome()
                }
                Divider()
            }
            Button("ウィンドウを選択", systemImage: "macwindow") {
                openWindows()
            }
            Button("モニターを選択", systemImage: "display.2") {
                session.requestMonitors()
                showingMonitors = true
            }
            if session.virtualAvailable {
                Button("仮想画面を表示", systemImage: "rectangle.on.rectangle") {
                    session.showDesktop(fit: fitSize)
                }
            }
            if session.virtualAvailable || session.supportsAppShortcuts {
                Button("変更したウィンドウを元に戻す", systemImage: "arrow.uturn.backward") {
                    session.restoreWindows()
                }
            }
            if session.viewMode != .screen {
                Button("メイン画面を表示", systemImage: "display") { session.showScreen() }
            }
            if session.virtualAvailable && VirtualScale.enabled {
                Menu("仮想画面の大きさ", systemImage: "arrow.up.left.and.arrow.down.right") {
                    Picker("仮想画面の大きさ", selection: $virtualScale) {
                        ForEach(VirtualScale.all, id: \.self) { scale in
                            Text(VirtualScale.label(scale, aspect: fitSize.height > 0 ? Double(fitSize.width / fitSize.height) : 0))
                                .tag(scale)
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
            if videoZoomed {
                Button("拡大を戻す", systemImage: "arrow.down.right.and.arrow.up.left") {
                    NotificationCenter.default.post(name: .duoResetZoom, object: nil)
                }
            }
            Button("カーソルを中央へ", systemImage: "scope") {
                NotificationCenter.default.post(name: .duoCenterCursor, object: nil)
            }
            Divider()
            Toggle("PC の音声を再生", systemImage: session.audioOn ? "speaker.wave.2.fill" : "speaker.slash", isOn: $audioOn)
            Menu("音量", systemImage: "speaker.wave.2") {
                Picker("音量", selection: $audioVolume) {
                    ForEach([3.0, 2.0, 1.5, 1.0, 0.75, 0.5, 0.25], id: \.self) { level in
                        Text("\(Int(level * 100))%").tag(level)
                    }
                }
                .pickerStyle(.inline)
            }
            Toggle("PC のスピーカーを消音", systemImage: "speaker.slash.circle", isOn: $muteLocal)
            Toggle("ゲームモード", systemImage: "gamecontroller", isOn: $gameMode)
                .disabled(posture == .cover)
            if posture == .cover {
                Picker("外画面のポインタ", selection: $coverPointerMode) {
                    Text("トラックパッド").tag(PointerMode.trackpad)
                    Text("直接タッチ").tag(PointerMode.direct)
                }
            }
            Menu("入力方法", systemImage: "keyboard") {
                Picker("入力方法", selection: $inputMode) {
                    ForEach(InputMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.systemImage).tag(mode)
                    }
                }
                .pickerStyle(.inline)
            }
            Menu("ショートカット", systemImage: "command") {
                ShortcutMenuItems(session: session)
            }
            Menu("クリップボードとファイル", systemImage: "doc.on.clipboard") {
                Button("iPhone → PC", systemImage: "arrow.up.doc") { session.sendClipboard() }
                Button("PC → iPhone", systemImage: "arrow.down.doc") { session.requestClipboard() }
                Divider()
                Button("写真を PC に送信", systemImage: "photo") {
                    sendToPCClipboard = false
                    showingPhotoPicker = true
                }
                Button("写真を PC のクリップボードにコピー", systemImage: "photo.on.rectangle") {
                    sendToPCClipboard = true
                    showingPhotoPicker = true
                }
                Button("ファイルを PC に送信", systemImage: "doc") {
                    sendToPCClipboard = false
                    showingFileImporter = true
                }
                Button("ファイルを PC のクリップボードにコピー", systemImage: "doc.on.clipboard") {
                    sendToPCClipboard = true
                    showingFileImporter = true
                }
            }
            Divider()
            Menu("PC の電源", systemImage: "power") {
                Button("スリープ", systemImage: "moon") { pendingPower = "sleep" }
                Button("再起動", systemImage: "arrow.clockwise") { pendingPower = "restart" }
                Button("シャットダウン", systemImage: "power") { pendingPower = "shutdown" }
            }
            Button("設定", systemImage: "slider.horizontal.3") { showingSettings = true }
            Button("切断", systemImage: "xmark.circle", role: .destructive) { session.disconnect() }
        } label: {
            if compact && labeled {
                BarGroupLabel(title: "その他", systemImage: "ellipsis")
            } else if compact {
                Image(systemName: "ellipsis").modifier(BarGroupIcon())
            } else {
                Image(systemName: "ellipsis")
                    .glassCircle(size: UIMetrics.buttonHeight)
                    .padding(UIMetrics.edgePadding)
            }
        }
        .padding(.top, compact ? 0 : safeInsets.top)
        .padding(.trailing, compact ? 0 : safeInsets.trailing)
    }

    /// 接続の画面の背景。暗い色に、ぼかした光を2つ置く
    private var backdrop: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.09)
            Circle()
                .fill(Color.blue.opacity(0.45))
                .frame(width: 420, height: 420)
                .blur(radius: 120)
                .offset(x: -140, y: -260)
            Circle()
                .fill(Color.purple.opacity(0.35))
                .frame(width: 380, height: 380)
                .blur(radius: 120)
                .offset(x: 160, y: 280)
        }
        .ignoresSafeArea()
    }

    private var connectForm: some View {
        connectFormContent
    }

    /// フォームの幅は、スクロールの外側で測る。中身の中で測ったり、測った値を状態に残したりすると、
    /// 裏から戻ったときなどに古い（広い）幅のままになり、中身が画面からはみ出すことがある
    private var connectFormContent: some View {
        GeometryReader { proxy in
        let formWidth = proxy.size.width - proxy.safeAreaInsets.leading - proxy.safeAreaInsets.trailing
        ScrollView {
          VStack(spacing: 0) {
            VStack(spacing: 24) {
                header
                    .padding(.top, 40)

                PCListSection { pc, savedToken in connect(pc, token: savedToken) }

                card(title: "画質", systemImage: "sparkles.tv") {
                    Picker("画質", selection: qualityChoice) {
                        Text("自動").tag(Self.autoChoice)
                        ForEach(VideoQuality.allCases) { q in
                            Text(q.shortLabel).tag(q.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("モバイル通信では、画質を下げると遅延が少なくなります")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let message = session.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .glass(in: RoundedRectangle(cornerRadius: UIMetrics.cardRadius, style: .continuous), tint: .red)
                        .transition(.opacity)
                }

                if session.state == .connecting {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text("接続中…").font(.headline)
                        }
                        Button("キャンセル", role: .cancel) { session.disconnect() }
                            .glassButton()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            // 外で測った幅（560 まで）に固定する。広い部品があっても、横にはみ出さないようにする
            .frame(width: formWidth > 0 ? min(formWidth, 560) : nil)
            .frame(maxWidth: .infinity)
            .animation(.spring(duration: 0.35), value: session.errorMessage)
            .animation(.spring(duration: 0.35), value: session.state)
          }
        }
        .scrollDismissesKeyboard(.interactively)
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "display")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 76, height: 76)
                .background(
                    LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .shadow(color: .blue.opacity(0.5), radius: 20, y: 8)
            Text("DuoRemote")
                .font(.largeTitle.bold())
                .foregroundStyle(.white)
            Text("iPhone から PC をリモート操作")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// 見出しと、ガラスの板
    private func card<Content: View>(title: String, systemImage: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(16)
            .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))
        }
    }

    /// 左にアイコンを置いた入力の欄
    private func field<Content: View>(systemImage: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            content()
        }
    }

    /// 全角の英数字と記号を半角にし、前後の空白と改行を取り除く
    static func cleaned(_ text: String) -> String {
        let halfWidth = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        return halfWidth.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 試すホストの並び。前回つながった方（家か外か）を先にする。空のものは除く
    private func hostCandidates() -> [String] {
        let all = [host, hostRemote]
        let first = lastHostIndex == 1 ? 1 : 0
        return [all[first], all[1 - first]].filter { !$0.isEmpty }
    }

    /// メニューに出す、今の接続先（「家（192.168.x.x）」など）
    private func hostDescription(_ active: String) -> String {
        if active == host { return "自宅（\(active)）" }
        if active == hostRemote { return "外出先（\(active)）" }
        return active
    }

    /// 選んだ PC につなぐ。接続の情報は、今のホスト・ポート・トークンとして覚える
    private func connect(_ pc: PCProfile, token savedToken: String) {
        if lastPCID != pc.id {
            lastPCID = pc.id
            lastHostIndex = 0
        }
        host = Self.cleaned(pc.host)
        hostRemote = Self.cleaned(pc.hostRemote)
        port = Self.cleaned(pc.port)
        token = Self.cleaned(savedToken)
        session.setAudio(audioOn, mixWithOthers: audioMix)
        session.setAudioVolume(audioVolume)
        session.setLocalMute(muteLocal)
        session.connect(hosts: hostCandidates(), port: Int(port) ?? 8765, token: token, quality: quality)
    }

    private func loadToken() {
        if let saved = Keychain.load("token") {
            token = saved
        } else if let old = UserDefaults.standard.string(forKey: "token") {
            // 0.4 までは、トークンを普通の設定にしまっていた。キーチェーンに移す
            token = old
            Keychain.save("token", old)
            UserDefaults.standard.removeObject(forKey: "token")
        }
    }
}


/// 画面の隅に出し続ける、PCとの往復の時間。この部品だけが、数字の変化を見る
struct LatencyBadge: View {
    @EnvironmentObject private var session: RemoteSession

    var body: some View {
        LatencyBadgeContent(latency: session.latency)
    }
}

private struct LatencyBadgeContent: View {
    @ObservedObject var latency: LatencyStore

    var body: some View {
        if let ms = latency.ms {
            HStack(spacing: 5) {
                Circle()
                    .fill(LatencyColor.color(ms: ms))
                    .frame(width: 6, height: 6)
                Text("\(ms)ms")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(.white.opacity(0.9))
            .glass(in: Capsule())
        }
    }
}

/// 右下の丸いボタン（ウィンドウ、トラックパッド、キーボード）の見た目をそろえる。高さ 44、最低の幅 52
struct BarButtonLabel: ViewModifier {
    var tint: Color
    /// 半開きの下の画面の帯に置く、帯のガラスボタン（高さ44）
    var compact = false

    func body(content: Content) -> some View {
        content
            .font(.body.weight(.semibold))
            .padding(.horizontal, compact ? 14 : 16)
            .frame(minWidth: compact ? 44 : 52, minHeight: compact ? UIMetrics.compactButtonHeight : UIMetrics.buttonHeight)
            .foregroundStyle(tint)
            .glass(in: Capsule(), interactive: true)
            .contentShape(Capsule())
    }
}


/// 下部に固定したキーボードとトラックパッドの高さを、親に伝える
private struct DockHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

