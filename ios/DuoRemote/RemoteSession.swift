import Foundation
import UIKit
import QuartzCore

/// PCのウィンドウ（一覧の1行）。
struct RemoteWindow: Identifiable, Equatable {
    let id: Int
    let title: String
    let app: String
    /// 出ている場所: main（本物の主モニター）、virtual（仮想画面）、other、none
    var place: String = "main"
}

/// 今、何を映しているか
enum ViewMode: Equatable {
    /// 本物の主モニター全体
    case screen
    /// 仮想画面（仮想ディスプレイ）全体
    case desktop
    /// ウィンドウ1つだけ
    case window
    /// 主モニター以外も含む、モニター1つ全体
    case monitor
}

/// つなぎ直したときに、同じ表示に戻すため、最後に頼んだ表示を覚えておく
private enum DisplayRequest {
    case desktop(fit: CGSize?)
    case window(RemoteWindow, fit: CGSize?, toVirtual: Bool)
    case monitor(RemoteMonitor)
}

/// 映像の画質。外（4G/5G）では低くすると、遅れがたまりにくい。
enum VideoQuality: String, CaseIterable, Identifiable {
    case high, medium, low

    var id: String { rawValue }

    var label: String {
        switch self {
        case .high: "高（元の解像度・60fps）"
        case .medium: "中（1080p・60fps）"
        case .low: "低（720p・30fps）"
        }
    }

    var shortLabel: String {
        switch self {
        case .high: "高"
        case .medium: "中"
        case .low: "低"
        }
    }

    /// hello で送る値
    var helloFields: [String: Any] {
        switch self {
        case .high: ["max_height": 0, "bitrate": 8000, "fps": 60]
        case .medium: ["max_height": 1080, "bitrate": 4000, "fps": 60]
        case .low: ["max_height": 720, "bitrate": 1500, "fps": 30]
        }
    }
}

/// 往復の時間（ミリ秒）。ping を送ってから pong が来るまで。LatencyBadge だけが見る
/// pad_state の中身
struct PadStatus: Equatable {
    let available: Bool
    let reason: String?
}

/// ゲームパッドの状態。0.001 より細かい違いは、同じとみなす
struct PadSnapshot: Equatable {
    let buttons: Int
    let lx: Double
    let ly: Double
    let rx: Double
    let ry: Double
    let lt: Double
    let rt: Double

    static let zero = PadSnapshot(buttons: 0, lx: 0, ly: 0, rx: 0, ry: 0, lt: 0, rt: 0)

    init(buttons: Int, lx: Double, ly: Double, rx: Double, ry: Double, lt: Double, rt: Double) {
        func q(_ v: Double) -> Double {
            guard v.isFinite else { return 0 }
            return (v * 1000).rounded() / 1000
        }
        self.buttons = buttons
        self.lx = q(lx)
        self.ly = q(ly)
        self.rx = q(rx)
        self.ry = q(ry)
        self.lt = q(lt)
        self.rt = q(rt)
    }
}

extension Notification.Name {
    /// ゲームが、ゲームパッドを振動させた。userInfo の "l"、"r"（Double、0.0〜1.0）。両方 0 なら止める
    static let duoRumble = Notification.Name("duoRumble")
    /// 姿勢や操作面を変える前に、古いジェスチャー・キー繰り返しを終了させる。
    static let duoInputBoundary = Notification.Name("duoInputBoundary")
}

@MainActor
final class LatencyStore: ObservableObject {
    @Published var ms: Int?
}

/// サーバーとのWebSocket接続。通信の取り決めは docs/protocol.md を参照。
@MainActor
public final class RemoteSession: ObservableObject {
    enum State: Equatable {
        case disconnected
        case connecting
        case connected
        /// 切れたので、つなぎ直している
        case reconnecting
    }

    /// 切れたときに、つなぎ直す回数の上限
    static let maxReconnectAttempts = 6
    /// 接続を始めてから、welcome を待つ時間
    static let connectTimeout: Duration = .seconds(10)
    /// 候補が2つ以上あるとき、最初の候補だけは短く待つ（だめなら、すぐ次の候補を試す）
    static let firstCandidateTimeout: Duration = .seconds(4)
    /// 接続中に ping を送る間隔と、pong が来なければ切れたとみなす時間
    static let pingInterval: Duration = .seconds(5)
    static let pingTimeout: TimeInterval = 10

    @Published private(set) var state: State = .disconnected
    @Published private(set) var errorMessage: String?
    @Published private(set) var videoSize: CGSize = .zero
    /// 今の映像の形（h264 か hevc）
    @Published private(set) var codec = "h264"
    /// 設定「H.265 を使う」
    static let useHEVCKey = "useHEVC"
    /// 設定「通信方式」（auto、tcp、udp）
    static let transportKey = "transportMode"
    /// 設定「仮想画面の大きさ」（仮想ディスプレイの高さの、標準（1080）に対する倍率。1.0、1.25、1.5、2.0）
    static let virtualScaleKey = "virtualScale"
    /// この端末の識別子（hello で送る）。初回に作って、ずっと同じ値を使う。
    /// サーバーは、同じ端末からのつなぎ直しを、前の接続（切れたのに残っている接続）と
    /// 置き換えるために使う。端末を識別するためだけの値で、認証には使わない
    static let deviceIDKey = "deviceID"
    static var deviceID: String {
        if let saved = UserDefaults.standard.string(forKey: deviceIDKey) {
            return saved
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: deviceIDKey)
        return created
    }

    /// 接続中に出すお知らせ（サーバーからのエラーなど）。数秒で消す
    @Published private(set) var notice: String?
    /// PCのウィンドウの一覧。requestWindows() で読み直す
    @Published private(set) var windows: [RemoteWindow] = []
    @Published private(set) var isLoadingWindows = false
    /// ウィンドウの小さい絵（`windows` の id ごと）。requestWindowThumbs() で頼む
    @Published private(set) var windowThumbs: [Int: UIImage] = [:]
    /// 頼んだが、まだ届かないもの
    @Published private(set) var windowThumbPending: Set<Int> = []
    /// 取れなかったもの（最小化しているウィンドウなど）。文字だけの表示にする
    @Published private(set) var windowThumbMissing: Set<Int> = []
    /// 表示しているウィンドウ。nilなら画面全体
    @Published private(set) var currentWindow: RemoteWindow?
    /// 1つ前に映していたウィンドウ。「前のウィンドウに戻る」ボタンで使う（アプリを閉じるまで覚える）
    @Published private(set) var previousWindow: RemoteWindow?
    /// ウィンドウを映した順（新しいものが先頭）。一覧を、最近使った順に並べるのに使う
    @Published private(set) var recentWindowIDs: [Int] = []
    @Published private(set) var viewMode: ViewMode = .screen
    /// PCのモニターの一覧。requestMonitors() で読み直す（MonitorPicker.swift）
    @Published var monitors: [RemoteMonitor] = []
    @Published var isLoadingMonitors = false
    /// 表示しているモニター。viewMode が .monitor のときだけ入る
    @Published private(set) var currentMonitor: RemoteMonitor?
    /// PCに、仮想ディスプレイのドライバーが入っている
    @Published private(set) var virtualAvailable = false
    /// PCに、仮想のゲームパッド（ViGEmBus）が入っている
    @Published private(set) var padAvailable = false
    /// この接続の役割。"control"（操作できる）か "view"（視聴だけ）。
    /// 古いサーバーは role を返さないので、そのときは操作できる（control）として扱う
    @Published private(set) var role = "control"
    /// 視聴だけの接続か
    var isViewer: Bool { role == "view" }
    /// 仮想のゲームパッドを作れたか（pad を初めて送ったあとに届く）。まだ届いていないときは nil
    @Published private(set) var padState: PadStatus?
    /// ゲームパッドを送ってよい（PC に部品があり、作れなかったと言われていない）
    var padUsable: Bool { padAvailable && padState?.available != false }
    /// 最後に送ったゲームパッドの状態と、その時刻。同じ状態は送らない。1秒に120回まで
    private var lastPad = PadSnapshot.zero
    private var lastPadSentAt: CFTimeInterval = 0
    /// 間引いたため、まだ送っていない最後の状態
    private var pendingPad: PadSnapshot?
    private var padFlushTask: Task<Void, Never>?
    /// サーバーに仮想のゲームパッドがある（pad を送って、pad_off をまだ送っていない）
    private var padSent = false
    private var padNoticeShown = false
    /// PCのIMEがオンか。サーバーが知らせてこないときはnil
    @Published private(set) var imeOn: Bool?
    /// 実際に入力を受けられる前面アプリ。古いサーバー・選択中の窓と不一致は nil。
    @Published private(set) var shortcutTarget: ShortcutTarget?
    @Published private(set) var supportsAppShortcuts = false
    private var switchingDisplay = false
    /// 旧サーバーでも確実に離すため、送信した押下を接続ごとに覚える。
    private var heldInputs = HeldRemoteInputs()
    private var releasingInput = false
    /// ローカルの一覧・ショートカット登録などに入力するときにPCへ漏らさない。
    private var uiInputSuspended = false
    /// 往復の時間（ミリ秒）。ping を送ってから pong が来るまで
    /// 往復の時間は、数秒おきに変わる。session の @Published にすると、そのたびに session を見ている画面
    /// すべてが作り直され、開いているメニューが更新されてスクロールが戻る。専用の入れ物に分ける
    let latency = LatencyStore()
    /// 今つながっているホスト（候補の1つ）。つながっていないときはnil
    @Published private(set) var activeHost: String?
    /// 映像と音を、今どちらで受け取っているか（"TCP" か "UDP"）
    @Published private(set) var transportName = "TCP"
    /// UDP の受け取り（つなげたときだけ）
    private var udpReceiver: UDPVideoReceiver?
    private var noticeTask: Task<Void, Never>?

    let renderer = H264Renderer()
    let audio = AudioPlayer()
    /// サーバーが、PCの音を送っている
    @Published private(set) var audioOn = false
    /// 音を始められなかった回数。画面側が、スイッチを戻すために見る
    @Published private(set) var audioFailures = 0
    /// 音を鳴らしたいか（画面のスイッチ）と、他のアプリの音と混ぜるか
    private var audioWanted = false
    private var audioMix = false

    /// ファイルの受け渡し（FileTransfer.swift）
    private(set) lazy var fileTransfer = FileTransfer(session: self)

    private(set) var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    /// つなぎ直すときに使う、接続先
    private var target: (hosts: [String], port: Int, token: String)?
    /// 今試している候補の番号（target.hosts の中）
    private var hostIndex = 0
    /// 最後にwelcomeまで届いた候補の番号。つなぎ直すときは、ここから試す
    private var lastGoodIndex = 0
    /// 今回の順番で、すでに試した候補の数
    private var triedInRound = 0
    /// 今の接続で、welcome が届いた
    private var welcomed = false
    private var reconnectAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    /// サーバーに断られた（トークンが違うなど）。このときは、つなぎ直さない
    private var rejected = false
    /// 最後に選んだウィンドウの大きさの合わせ先。つなぎ直したときに、同じ表示に戻すため
    private var lastDisplay: DisplayRequest?
    private var quality = VideoQuality.high
    /// 画質を自動で変えるとき、その決まりと、今の画質。自動でないときは nil
    private var autoQuality: AutoQuality?
    @Published private(set) var autoLevel: VideoQuality?
    /// 設定「画質を通信に合わせて自動で変える」
    static let autoQualityKey = "autoQuality"
    /// アプリが裏に回ったので、接続を閉じている。前に戻ったら、つなぎ直す
    private var suspended = false

    /// 接続を始めてから welcome が来るまでの見張り
    private var connectWatchdog: Task<Void, Never>?
    /// 接続中の ping の送信と、pong の見張り
    private var heartbeat: Task<Void, Never>?
    private var pingCounter = 0
    /// 送った ping の番号と、送った時刻
    private var pendingPings: [Int: Date] = [:]

    public var isConnectedOrReconnecting: Bool { state == .connected || state == .reconnecting }

    public init() {
        audio.onFailure = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.audioOn = false
                self.audioFailures += 1
                self.show(notice: "音声: \(message)")
            }
        }
    }

    /// hosts は、試す順のホストの並び。空のものと重なりは除く。
    /// 最初の候補でつながらなければ、すぐ次の候補を試す
    func connect(hosts: [String], port: Int, token: String, quality: VideoQuality) {
        disconnect()
        uiInputSuspended = false
        errorMessage = nil
        self.quality = quality
        autoQuality = nil
        autoLevel = nil

        var list: [String] = []
        for host in hosts where !host.isEmpty && !list.contains(host) {
            list.append(host)
        }
        guard !list.isEmpty, list.allSatisfy({ Self.url(host: $0, port: port) != nil }) else {
            errorMessage = "接続先が正しくありません"
            return
        }
        target = (list, port, token)
        lastGoodIndex = 0
        beginRound()
        state = .connecting
        open()
    }

    private static func url(host: String, port: Int) -> URL? {
        URL(string: "ws://\(host):\(port)/")
    }

    /// 候補を試す順番を、最後につながった候補から始め直す
    private func beginRound() {
        hostIndex = lastGoodIndex
        triedInRound = 0
    }

    /// 次の候補に移れるなら、移って true を返す
    private func advanceCandidate() -> Bool {
        guard let target, triedInRound + 1 < target.hosts.count else { return false }
        triedInRound += 1
        hostIndex = (hostIndex + 1) % target.hosts.count
        return true
    }

    private func open() {
        guard let target, target.hosts.indices.contains(hostIndex),
              let url = Self.url(host: target.hosts[hostIndex], port: target.port) else { return }
        rejected = false
        welcomed = false
        let task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = 16 * 1024 * 1024
        self.task = task
        task.resume()

        var hello: [String: Any] = ["t": "hello", "v": 1, "token": target.token, "client": "ios", "device": Self.deviceID, "shortcuts": true]
        // つなぎ直しのときは、自動で下げた画質のまま始める
        hello.merge((autoQuality?.current ?? quality).helloFields) { _, new in new }
        // H.265 は、同じ画質で通信量が H.264 の半分くらい。この端末が速く読めて、設定でオフにしていなければ、先に頼む
        let useHEVC = UserDefaults.standard.object(forKey: Self.useHEVCKey) as? Bool ?? true
        hello["codecs"] = (useHEVC && H264Renderer.supportsHEVC) ? ["hevc", "h264"] : ["h264"]
        // 通信方式。tcp のときは、何も付けない（取り決めの、初めの値）
        let transport = UserDefaults.standard.string(forKey: Self.transportKey) ?? "tcp"
        if transport == "udp" || transport == "auto" { hello["transport"] = transport }
        let helloData = (try? JSONSerialization.data(withJSONObject: hello)) ?? Data()
        let renderer = self.renderer

        // 受け取りは、画面を描くスレッド（メインスレッド）とは別で動かす。
        // 映像はそのままデコーダーに渡し、制御メッセージだけをメインスレッドに渡す
        let player = self.audio
        receiveTask = Task.detached { [weak self] in
            do {
                try await task.send(.string(String(decoding: helloData, as: UTF8.self)))
                while !Task.isCancelled {
                    switch try await task.receive() {
                    case .data(let data):
                        Self.handleBinary(data, video: renderer, audio: player)
                    case .string(let text):
                        await self?.handleControl(text, from: task)
                    @unknown default:
                        break
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.fail(task)
            }
        }

        // welcome が来なければ、接続に失敗したことにする。
        // 候補が複数あるときは、各回の最初の候補だけ、短く待つ
        let timeout = (triedInRound == 0 && target.hosts.count > 1)
            ? Self.firstCandidateTimeout : Self.connectTimeout
        connectWatchdog?.cancel()
        connectWatchdog = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled, self.task === task, self.state != .connected else { return }
            self.fail(task)
        }
    }

    /// `welcome` に `udp_port` と `udp_key` があれば、UDP で受け取る準備をする。
    /// つながったら、サーバーに `transport`（udp）を送って、切り替える。
    /// つながらなかったときは、`auto` なら、そのまま TCP で続ける。`udp` なら、知らせる（TCP のまま続ける）
    private func startUDP(from json: [String: Any]) {
        udpReceiver?.stop()
        udpReceiver = nil
        transportName = "TCP"
        guard let port = json["udp_port"] as? Int, let key = json["udp_key"] as? String,
              let hosts = target?.hosts, hosts.indices.contains(hostIndex) else { return }
        let wanted = UserDefaults.standard.string(forKey: Self.transportKey) ?? "tcp"
        guard wanted == "udp" || wanted == "auto" else { return }
        let receiver = UDPVideoReceiver(
            host: hosts[hostIndex], port: port, udpKey: key, video: renderer, audio: audio,
            onBound: { [weak self] in
                Task { @MainActor in
                    guard let self, self.udpReceiver != nil else { return }
                    self.transportName = "UDP"
                    self.send(["t": "transport", "mode": "udp"])
                }
            },
            onFailed: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.udpReceiver = nil
                    self.transportName = "TCP"
                    if wanted == "udp" {
                        self.show(notice: "UDP がつながりませんでした。TCP で続けます")
                    }
                }
            }
        )
        udpReceiver = receiver
        receiver?.start()
    }

    /// バイナリのフレーム（先頭: フラグ(1) + タイムスタンプ(4) + 中身）を、映像か音に振り分ける。
    /// フラグの bit1 が立っていれば音（PCM）、立っていなければ映像（H.264）
    private nonisolated static func handleBinary(_ data: Data, video: H264Renderer, audio: AudioPlayer) {
        guard data.count > 5, let flags = data.first else { return }
        let body = data.dropFirst(5)
        if flags == fileFrameFlag {
            // ファイルの中身（フラグ 0x04 + id(4、ビッグエンディアン) + 中身）。受信のスレッドで書く
            let start = data.startIndex
            let id = data[start + 1..<start + 5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            FileTransfer.receiver.append(id: id, data: Data(body))
            return
        }
        if flags & 0x02 != 0 {
            audio.enqueue(Data(body))
            return
        }
        let start = data.startIndex
        let timestamp = data[(start + 1)..<(start + 5)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        video.enqueue(accessUnit: body, timestampMs: timestamp)
    }

    /// 接続中は ping を送り、pong が来なくなったら、切れたとみなしてつなぎ直す
    private func startHeartbeat(for task: URLSessionWebSocketTask) {
        heartbeat?.cancel()
        pendingPings = [:]
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                guard let self, !Task.isCancelled, self.task === task else { return }
                if let oldest = self.pendingPings.values.min(),
                   Date().timeIntervalSince(oldest) > Self.pingTimeout {
                    self.fail(task)
                    return
                }
                self.pingCounter += 1
                self.pendingPings[self.pingCounter] = Date()
                self.send(["t": "ping", "n": self.pingCounter])
            }
        }
    }

    // MARK: - アプリが裏に回ったとき

    /// アプリが裏に回ったら、接続を閉じる（映像を受け取り続けても、表示できないため）。接続先は覚えておく
    func enterBackground() {
        guard isConnectedOrReconnecting, target != nil else { return }
        suspended = true
        reconnectTask?.cancel()
        reconnectTask = nil
        close(code: .goingAway)
        state = .reconnecting
    }

    /// 前に戻ったら、つなぎ直す。見ていたウィンドウの表示にも戻す
    func becomeActive() {
        guard suspended else { return }
        suspended = false
        guard target != nil else { return }
        reconnectAttempts = 0
        state = .reconnecting
        beginRound()
        open()
    }

    /// 画質を変える。接続中なら、つなぎ直して反映する。
    /// force は、画質は同じで、自動かどうかだけが変わったとき（自動は設定から読む）
    func setQuality(_ quality: VideoQuality, force: Bool = false) {
        guard quality != self.quality || force else { return }
        self.quality = quality
        autoQuality = nil // 選び直した画質から、自動の判断をやり直す
        guard state == .connected, target != nil else { return }
        close(code: .goingAway)
        reconnectAttempts = 0
        state = .reconnecting
        beginRound()
        open()
    }

    /// 自分から切る。つなぎ直しもやめる
    func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        target = nil
        activeHost = nil
        reconnectAttempts = 0
        suspended = false
        currentWindow = nil
        currentMonitor = nil
        viewMode = .screen
        lastDisplay = nil
        close(code: .normalClosure)
        state = .disconnected
    }

    private func close(code: URLSessionWebSocketTask.CloseCode) {
        releaseInputBoundary()
        receiveTask?.cancel()
        receiveTask = nil
        connectWatchdog?.cancel()
        connectWatchdog = nil
        heartbeat?.cancel()
        heartbeat = nil
        pendingPings = [:]
        latency.ms = nil
        task?.cancel(with: code, reason: nil)
        task = nil
        udpReceiver?.stop()
        udpReceiver = nil
        transportName = "TCP"
        fileTransfer.cancelAll()
        renderer.reset()
        audio.stop()
        audioOn = false
        resetPad()
        resetView()
    }

    private func fail(_ failedTask: URLSessionWebSocketTask) {
        // 前の接続の知らせが遅れて届いたときは、何もしない
        guard failedTask === task else { return }
        let wasConnecting = state == .connecting
        // サーバーが閉じた理由。1000（正常）は、別の端末がつながったときなど。
        // このときにつなぎ直すと、別の端末を追い出してしまうので、つなぎ直さない
        let closedNormally = failedTask.closeCode == .normalClosure
        let window = currentWindow
        receiveTask = nil
        close(code: .goingAway)

        // welcome が来る前に失敗したら、まだ試していない候補を、すぐ試す
        // （断られたとき、サーバーが正常に閉じたときは、別の候補でも同じなので試さない）
        if !welcomed, !rejected, !closedNormally, advanceCandidate() {
            currentWindow = window // つなぎ直しの途中なら、同じウィンドウの表示に戻す
            open()
            return
        }

        if !wasConnecting, !rejected, !closedNormally, target != nil,
           reconnectAttempts < Self.maxReconnectAttempts {
            currentWindow = window // つなぎ直したら、同じウィンドウの表示に戻す
            scheduleReconnect()
            return
        }

        if errorMessage == nil {
            if wasConnecting {
                errorMessage = "接続できませんでした。サーバーが起動しているか、ホストとトークンを確認してください"
            } else if closedNormally {
                errorMessage = "接続が切断されました。別の端末が接続したか、サーバーが停止した可能性があります"
            } else {
                errorMessage = "接続が切断され、再接続できませんでした"
            }
        }
        target = nil
        activeHost = nil
        reconnectAttempts = 0
        currentWindow = nil
        currentMonitor = nil
        viewMode = .screen
        lastDisplay = nil
        state = .disconnected
    }

    private func scheduleReconnect() {
        state = .reconnecting
        reconnectAttempts += 1
        // 1, 2, 4, 8秒…と間をあける（10秒まで）
        let delay = min(pow(2, Double(reconnectAttempts - 1)), 10)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.state == .reconnecting else { return }
            self.beginRound()
            self.open()
        }
    }

    /// 切れたときに、ゲームパッドの状態を忘れる（サーバーは、切断で取り外す）
    private func resetPad() {
        padAvailable = false
        padState = nil
        padFlushTask?.cancel()
        padFlushTask = nil
        pendingPad = nil
        lastPad = .zero
        lastPadSentAt = 0
        padSent = false
        padNoticeShown = false
    }

    private func resetView() {
        imeOn = nil
        shortcutTarget = nil
        supportsAppShortcuts = false
        switchingDisplay = false
        windows = []
        isLoadingWindows = false
        windowThumbs = [:]
        windowThumbPending = []
        windowThumbMissing = []
        monitors = []
        isLoadingMonitors = false
        noticeTask?.cancel()
        notice = nil
    }

    // MARK: - 入力の境界

    /// 先に各入力面の認識中のタッチと繰り返しを止め、残った押下を離す。
    /// サーバーが旧版でも通常の up と pad_off で解放。通信断はサーバー側の切断処理で解放する。
    func releaseInputBoundary() {
        guard !releasingInput else { return }
        releasingInput = true
        defer { releasingInput = false }
        NotificationCenter.default.post(name: .duoInputBoundary, object: self)
        PhysicalController.shared.requireNeutral(session: self)
        for message in heldInputs.takeReleases() { transmit(message) }
        sendPadOff()
        if supportsAppShortcuts && !isViewer { transmit(["t": "release_inputs"]) }
    }

    func setUIInputSuspended(_ suspended: Bool) {
        guard suspended != uiInputSuspended else { return }
        if suspended { releaseInputBoundary() }
        uiInputSuspended = suspended
    }

    /// 送信を開始した後に古いアプリ用ボタンを押せないようにする。
    private func beginDisplaySwitch() {
        releaseInputBoundary()
        shortcutTarget = nil
        switchingDisplay = true
    }

    /// アプリ連動の組み合わせはサーバーで実際の前面を再照合する。
    func sendAppShortcut(_ chord: ShortcutChord, to target: ShortcutTarget) {
        guard state == .connected, !isViewer, supportsAppShortcuts,
              !switchingDisplay, shortcutTarget == target,
              viewMode != .window || currentWindow?.id == target.windowID else { return }
        send(["t": "app_shortcut", "app_id": target.appID, "window_id": target.windowID,
              "mods": chord.modifiers, "sc": chord.key])
    }

    // MARK: - キーと文字

    /// 確定した文字を送る。長いときは、決まりの上限（4096文字）ごとに分ける
    func sendText(_ text: String) {
        var rest = Substring(text)
        while !rest.isEmpty {
            let part = rest.prefix(4096)
            send(["t": "text", "s": String(part)])
            rest = rest.dropFirst(part.count)
        }
    }

    /// 仮想キーコードのキーを押して離す。modifiers（Ctrl、Shiftなど）があれば、それを押したまま押す
    func tapKey(vk: Int, modifiers: [Int] = []) {
        for m in modifiers { send(["t": "key", "vk": m, "d": "down"]) }
        send(["t": "key", "vk": vk, "d": "down"])
        send(["t": "key", "vk": vk, "d": "up"])
        for m in modifiers.reversed() { send(["t": "key", "vk": m, "d": "up"]) }
    }

    /// キーの位置（スキャンコード）で押す・離す。Bluetoothキーボード用
    func sendScan(_ sc: Int, down: Bool) {
        send(["t": "key", "sc": sc, "d": down ? "down" : "up"])
    }

    // MARK: - ゲームパッド

    /// 送る頻度の上限（1秒に120回）
    private static let padMinInterval: CFTimeInterval = 1.0 / 120.0

    /// ゲームパッドの今の状態を送る。ボタンはビット（docs/protocol.md の「ゲームパッド」）、
    /// スティックは -1.0〜1.0（ly、ry は上が正）、トリガーは 0.0〜1.0。
    /// 同じ状態は続けて送らない。頻度が高いときは間引き、最後の状態はあとで必ず送る
    func sendPad(buttons: Int, lx: Double, ly: Double, rx: Double, ry: Double, lt: Double, rt: Double) {
        guard padUsable, state == .connected, !isViewer, !uiInputSuspended else { return }
        let snapshot = PadSnapshot(buttons: buttons, lx: lx, ly: ly, rx: rx, ry: ry, lt: lt, rt: rt)
        if snapshot == lastPad && pendingPad == nil { return }
        let now = CACurrentMediaTime()
        let wait = lastPadSentAt + Self.padMinInterval - now
        if wait <= 0 {
            padFlushTask?.cancel()
            padFlushTask = nil
            pendingPad = nil
            transmitPad(snapshot, at: now)
            return
        }
        // 間引く。最後の状態だけ覚えておき、間隔があいたら送る
        pendingPad = snapshot
        guard padFlushTask == nil else { return }
        padFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.padFlushTask = nil
            if let pending = self.pendingPad {
                self.pendingPad = nil
                self.transmitPad(pending, at: CACurrentMediaTime())
            }
        }
    }

    private func transmitPad(_ snapshot: PadSnapshot, at time: CFTimeInterval) {
        lastPadSentAt = time
        guard snapshot != lastPad else { return }
        lastPad = snapshot
        padSent = true
        send([
            "t": "pad", "b": snapshot.buttons,
            "lx": snapshot.lx, "ly": snapshot.ly, "rx": snapshot.rx, "ry": snapshot.ry,
            "lt": snapshot.lt, "rt": snapshot.rt,
        ])
    }

    /// 仮想のゲームパッドを取り外す。送っていない状態は捨てる。pad を送っていなければ、何もしない
    func sendPadOff() {
        padFlushTask?.cancel()
        padFlushTask = nil
        pendingPad = nil
        lastPad = .zero
        guard padSent else { return }
        padSent = false
        send(["t": "pad_off"])
    }

    // MARK: - クリップボード

    /// 決まりの上限（docs/protocol.md の clip_set）
    static let maxClipLength = 100_000

    /// iPhoneのクリップボードの文字を、PCのクリップボードに入れる
    func sendClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            show(notice: "iPhone のクリップボードが空です")
            return
        }
        guard text.unicodeScalars.count <= Self.maxClipLength else {
            show(notice: "テキストが長すぎます（最大 \(Self.maxClipLength) 文字）")
            return
        }
        send(["t": "clip_set", "s": text])
    }

    /// PCのクリップボードの中身を、もらう。文字なら clip が返り、iPhoneのクリップボードに入れる。
    /// ファイルや画像なら、file_begin などで届く（FileTransfer.swift）
    func requestClipboard() {
        send(["t": "clip_pull"])
    }

    func setIME(_ on: Bool) {
        send(["t": "ime", "on": on])
    }

    /// IMEのオンとオフを、入れ替える（PCが知らせてきた今の状態の、反対にする）
    func toggleIME() {
        setIME(!(imeOn ?? false))
    }

    // MARK: - 音

    /// 音を鳴らすか決める。つながっていなければ覚えておき、つながったときに始める。
    /// mixWithOthers がオフのとき、音を鳴らす間は、他のアプリの音（YouTube など）が止まる
    func setAudio(_ on: Bool, mixWithOthers: Bool) {
        audioWanted = on
        audioMix = mixWithOthers
        if !on {
            audio.stop()
            audioOn = false
        }
        guard state == .connected else { return }
        requestAudio()
    }

    /// PC の音の音量（0〜1）。iPhone で鳴らす音だけが変わる
    func setAudioVolume(_ value: Double) {
        audio.setVolume(Float(value))
    }

    /// 接続している間、PC のスピーカーを消音にするか。つながったとき、つなぎ直したときも、送り直す
    func setLocalMute(_ on: Bool) {
        muteLocal = on
        if state == .connected { send(["t": "local_mute", "on": on]) }
    }

    private var muteLocal = false

    private func requestAudio() {
        if audioWanted {
            // 音は Opus で圧縮して受け取る（PCM の約 1.5Mbps が、約 0.1Mbps になる）。Opus は 48000Hz だけ。
            // 低画質のときは、モノラルにして、さらに軽くする
            let low = quality == .low
            send(["t": "audio", "on": true, "codec": "opus", "rate": 48000, "channels": low ? 1 : 2])
        } else {
            send(["t": "audio", "on": false])
        }
    }

    // MARK: - 表示する範囲

    /// 視聴の接続が、操作を引き継ぐ。今の操作側は切られ、状態はこちらが引き継ぐ
    func requestTakeover() {
        send(["t": "takeover"])
    }

    func requestWindows() {
        isLoadingWindows = true
        send(["t": "list_windows"])
    }

    /// ウィンドウの小さい絵を頼む。届いたものから順に、windowThumbs に入る。
    /// 前に届いた絵は、新しいのが届くまで残す（一覧が、ちらつかないように）
    func requestWindowThumbs(_ ids: [Int], width: Int = 360) {
        let ids = Array(ids.prefix(40))
        guard !ids.isEmpty else { return }
        windowThumbPending = Set(ids)
        windowThumbMissing.subtract(ids)
        send(["t": "window_thumb", "ids": ids, "w": width])
    }

    /// ウィンドウ1つだけを表示する。fitがあれば、ウィンドウの大きさをその縦横比に変える（iPhoneの画面のポイント数）。
    /// toVirtual が true なら、ウィンドウを仮想画面に移して、そこで映す（fit は、仮想画面の縦横比を決めるのに使う）
    func showWindow(_ window: RemoteWindow, fit: CGSize?, toVirtual: Bool = false) {
        beginDisplaySwitch()
        lastDisplay = .window(window, fit: fit, toVirtual: toVirtual)
        var message: [String: Any] = ["t": "mode", "mode": "window", "id": window.id]
        addFit(fit, to: &message)
        if toVirtual {
            message["to_virtual"] = true
            addVirtualScale(to: &message)
        }
        send(message)
    }

    /// 仮想画面（仮想ディスプレイ）全体を表示する。fit の縦横比に近い解像度にする
    func showDesktop(fit: CGSize?) {
        beginDisplaySwitch()
        lastDisplay = .desktop(fit: fit)
        var message: [String: Any] = ["t": "mode", "mode": "desktop"]
        addFit(fit, to: &message)
        addVirtualScale(to: &message)
        send(message)
    }

    /// モニター1つ全体を表示する
    func showMonitor(_ monitor: RemoteMonitor) {
        beginDisplaySwitch()
        lastDisplay = .monitor(monitor)
        send(["t": "mode", "mode": "monitor", "id": monitor.id])
    }

    func showScreen() {
        beginDisplaySwitch()
        lastDisplay = nil
        send(["t": "mode", "mode": "screen"])
    }

    /// ウィンドウを、仮想画面に持ってくる（表示は、そのまま）。切断すると、元の位置に戻る
    func bringWindow(_ window: RemoteWindow) {
        releaseInputBoundary()
        send(["t": "bring", "id": window.id])
    }

    /// 持ってきたウィンドウを、すべて元の位置に戻す
    func restoreWindows() {
        releaseInputBoundary()
        send(["t": "restore"])
    }

    /// PC の電源を操作する（action は shutdown、restart、sleep）。force は、開いているアプリを強制的に閉じる
    func power(_ action: String, force: Bool = false) {
        send(["t": "power", "action": action, "force": force])
    }

    /// 画面の大きさが変わったとき（回した、Duoを開閉した）、今の表示を、新しい大きさに合わせ直す
    func refreshDisplay(fit: CGSize) {
        switch lastDisplay {
        case .desktop?:
            showDesktop(fit: fit)
        case .window(let window, let oldFit, let toVirtual)?:
            if oldFit != nil { showWindow(window, fit: fit, toVirtual: toVirtual) }
        case .monitor?, nil:
            break
        }
    }

    /// 仮想ディスプレイの解像度を、大きくする設定（標準のときは付けない）
    private func addVirtualScale(to message: inout [String: Any]) {
        guard VirtualScale.enabled else { return }
        let scale = UserDefaults.standard.object(forKey: Self.virtualScaleKey) as? Double ?? 1.0
        if scale > 1.0 { message["vscale"] = min(scale, 2.0) }
    }

    private func addFit(_ fit: CGSize?, to message: inout [String: Any]) {
        if let fit, fit.width > 0, fit.height > 0 {
            message["fit_w"] = Double(fit.width)
            message["fit_h"] = Double(fit.height)
        }
    }

    func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// 入力などの制御メッセージを送る。呼んだ順にサーバーへ届く。
    /// 送れなかった場合は、受信の側で切断として扱われるので、ここでは何もしない。
    func send(_ object: [String: Any]) {
        guard state == .connected, task != nil else { return }
        // 入力は視聴側からは送らず、旧い接続の押下も記録しない。
        let kind = object["t"] as? String
        if ["key", "button", "pad", "move", "move_rel", "scroll", "text", "ime", "app_shortcut"].contains(kind ?? "") {
            if isViewer || uiInputSuspended { return }
        }
        heldInputs.record(object)
        transmit(object)
    }

    private func transmit(_ object: [String: Any]) {
        guard state == .connected, let task,
              let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        task.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func handleControl(_ text: String, from source: URLSessionWebSocketTask) {
        // 閉じた接続から遅れて届いたものは捨てる
        guard source === task else { return }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["t"] as? String else { return }

        switch type {
        case "welcome":
            let auto = UserDefaults.standard.object(forKey: Self.autoQualityKey) as? Bool ?? true
            if auto {
                // つなぎ直しのときは、それまでの画質から続ける
                autoQuality = AutoQuality(ceiling: quality, current: autoQuality?.current)
                autoLevel = autoQuality?.current
            } else {
                autoQuality = nil
                autoLevel = nil
            }
            renderer.setCodec(json["codec"] as? String ?? "h264")
            codec = json["codec"] as? String ?? "h264"
            if let w = json["w"] as? Int, let h = json["h"] as? Int {
                videoSize = CGSize(width: w, height: h)
            }
            virtualAvailable = json["virtual"] as? Bool ?? false
            padAvailable = json["pad"] as? Bool ?? false
            role = json["role"] as? String ?? "control"
            supportsAppShortcuts = json["shortcuts"] as? Bool ?? false
            shortcutTarget = nil
            switchingDisplay = false
            // 重ねキーボードの表示を、つないだ PC のキーボード配列に合わせる
            if let kbd = json["kbd"] as? String, let pcLayout = OverlayKeyboardLayout(rawValue: kbd) {
                UserDefaults.standard.set(pcLayout.rawValue, forKey: OverlayKeyboard.layoutKey)
            }
            let reconnected = state == .reconnecting
            // 受信待ちに触れたキーやパッドの繰り返しを、新しい接続へ持ち込まない。
            releaseInputBoundary()
            welcomed = true
            lastGoodIndex = hostIndex
            if let hosts = target?.hosts, hosts.indices.contains(hostIndex) {
                activeHost = hosts[hostIndex]
            }
            state = .connected
            errorMessage = nil
            reconnectAttempts = 0
            connectWatchdog?.cancel()
            connectWatchdog = nil
            startHeartbeat(for: source)
            startUDP(from: json)
            if audioWanted { requestAudio() }
            if muteLocal { send(["t": "local_mute", "on": true]) }
            if reconnected {
                show(notice: "再接続しました")
                // サーバーは本物の画面全体から始めるので、見ていた表示（仮想画面、ウィンドウ）に戻す
                switch lastDisplay {
                case .desktop(let fit)?:
                    showDesktop(fit: fit)
                case .window(let window, let fit, let toVirtual)?:
                    showWindow(window, fit: fit, toVirtual: toVirtual)
                case .monitor(let monitor)?:
                    showMonitor(monitor)
                case nil:
                    break
                }
            }
        case "pad_state":
            let available = json["available"] as? Bool ?? false
            let reason = json["reason"] as? String
            padState = PadStatus(available: available, reason: reason)
            if !available && !padNoticeShown {
                padNoticeShown = true
                show(notice: reason.map { "ゲームパッド: \($0)" } ?? "ゲームパッドを使えません")
            }
        case "rumble":
            let l = (json["l"] as? NSNumber)?.doubleValue ?? 0
            let r = (json["r"] as? NSNumber)?.doubleValue ?? 0
            NotificationCenter.default.post(
                name: .duoRumble, object: nil, userInfo: ["l": l, "r": r]
            )
        case "resize":
            if let w = json["w"] as? Int, let h = json["h"] as? Int {
                videoSize = CGSize(width: w, height: h)
            }
        case "pong":
            if let n = json["n"] as? Int, let sent = pendingPings.removeValue(forKey: n) {
                latency.ms = Int(Date().timeIntervalSince(sent) * 1000)
                // これより前の ping は、返事が来なかったものとして忘れる
                pendingPings = pendingPings.filter { $0.key > n }
            }
        case "stats":
            guard var auto = autoQuality, let dropped = json["dropped"] as? Int else { break }
            let next = auto.update(dropped: dropped, latencyMs: latency.ms)
            autoQuality = auto // 変えなかったときも、数えた状態（続けて悪かった回数など）を残す
            if let next {
                autoLevel = next
                var message: [String: Any] = ["t": "quality"]
                message.merge(next.helloFields) { _, new in new }
                send(message)
                show(notice: "通信状況に合わせて画質を\(next.shortLabel)に変更しました")
            }
        case "audio_state":
            if json["on"] as? Bool == true, audioWanted,
               let rate = json["rate"] as? Int, let channels = json["channels"] as? Int {
                // 古いサーバーは codec を返さない（PCM で送ってくる）
                audio.start(rate: rate, channels: channels, codec: json["codec"] as? String ?? "pcm", mixWithOthers: audioMix)
                audioOn = true
            } else {
                audio.stop()
                audioOn = false
                if audioWanted, let reason = json["reason"] as? String {
                    audioFailures += 1
                    show(notice: "音声: \(reason)")
                }
            }
        case "clip":
            let text = json["s"] as? String ?? ""
            if text.isEmpty {
                show(notice: "PC のクリップボードが空です")
            } else {
                UIPasteboard.general.string = text
                show(notice: "iPhone のクリップボードにコピーしました")
            }
        case "ime_state":
            imeOn = json["on"] as? Bool
        case "foreground_app":
            // 通信で遅れてきた以前の前面情報は、表示切替の応答まで使わない。
            if supportsAppShortcuts, !isViewer, !switchingDisplay,
               let app = json["app_id"] as? String, ShortcutTarget.validAppID(app),
               let id = json["window_id"] as? Int, id > 0,
               viewMode != .window || id == currentWindow?.id {
                let target = ShortcutTarget(appID: app, label: json["label"] as? String ?? app, windowID: id)
                if shortcutTarget != target { shortcutTarget = target }
            } else if shortcutTarget != nil {
                shortcutTarget = nil
            }
        case "windows":
            let list = json["list"] as? [[String: Any]] ?? []
            windows = list.compactMap { item in
                guard let id = item["id"] as? Int else { return nil }
                return RemoteWindow(
                    id: id,
                    title: item["title"] as? String ?? "",
                    app: item["app"] as? String ?? "",
                    place: item["where"] as? String ?? "main"
                )
            }
            isLoadingWindows = false
            // 消えたウィンドウの絵は、捨てる
            let alive = Set(windows.map(\.id))
            windowThumbs = windowThumbs.filter { alive.contains($0.key) }
            // 閉じたウィンドウには、戻れない
            if let previous = previousWindow, !alive.contains(previous.id) { previousWindow = nil }
            recentWindowIDs = recentWindowIDs.filter { alive.contains($0) }
            windowThumbMissing.formIntersection(alive)
        case "transport":
            // サーバーが、映像と音の送り方を変えた（UDP が途切れて、TCP に戻したときなど）
            if json["mode"] as? String == "tcp" {
                udpReceiver?.stop()
                udpReceiver = nil
                transportName = "TCP"
            }
        case "window_thumb":
            guard let id = json["id"] as? Int else { break }
            windowThumbPending.remove(id)
            if let text = json["jpeg"] as? String, let data = Data(base64Encoded: text), let image = UIImage(data: data) {
                windowThumbs[id] = image
                windowThumbMissing.remove(id)
            } else {
                windowThumbs[id] = nil
                windowThumbMissing.insert(id)
            }
        case "mode":
            switchingDisplay = false
            shortcutTarget = nil
            switch json["mode"] as? String {
            case "window":
                if let id = json["id"] as? Int {
                    let title = json["title"] as? String ?? ""
                    let next = windows.first { $0.id == id } ?? RemoteWindow(id: id, title: title, app: "")
                    if let old = currentWindow, old.id != next.id { previousWindow = old }
                    currentWindow = next
                    recentWindowIDs = Array(([id] + recentWindowIDs.filter { $0 != id }).prefix(30))
                    currentMonitor = nil
                    viewMode = .window
                }
            case "monitor":
                if let id = json["id"] as? String {
                    currentWindow = nil
                    currentMonitor = monitors.first { $0.id == id }
                        ?? RemoteMonitor(id: id, name: json["name"] as? String ?? id)
                    viewMode = .monitor
                }
            case "desktop":
                currentWindow = nil
                currentMonitor = nil
                viewMode = .desktop
            default:
                currentWindow = nil
                currentMonitor = nil
                viewMode = .screen
            }
        case "monitors":
            handleMonitors(json)
        case "role":
            // takeover の前後で、古い入力経路の押下を新しい権限に持ち込まない。
            releaseInputBoundary()
            shortcutTarget = nil
            role = json["role"] as? String ?? "control"
            if let pad = json["pad"] as? Bool { padAvailable = pad }
            if role == "control" { show(notice: "操作を引き継ぎました") }
        case "file_begin", "file_end", "file_saved":
            fileTransfer.handleControl(type, json)
        case "notice":
            if let message = json["message"] as? String { show(notice: message) }
        case "brought":
            let title = json["title"] as? String ?? "ウィンドウ"
            show(notice: "「\(title)」を仮想画面に移動しました")
            requestWindows() // 一覧の「出ている場所」を、読み直す
        case "error":
            switchingDisplay = false
            let message = (json["message"] as? String) ?? "サーバーでエラーが発生しました"
            if state == .connected {
                show(notice: message)
            } else {
                // つながる前のエラーは、断られたということ（トークンが違うなど）
                rejected = true
                errorMessage = message
            }
        default:
            break
        }
    }
}

/// 仮想画面の大きさ（仮想ディスプレイの解像度の倍率）。標準は、高さ 1080。
/// 縦横比は、iPhone の画面に合わせる。サーバーは、設定ファイルにある解像度から、近いものを選ぶので、画面に出す大きさは「約」
enum VirtualScale {
    /// いまは止めている（PC の設定ファイルの解像度が、高さ 1080 だけのため、大きくならない）。
    /// 設定と、メニューを出さず、サーバーにも送らない。また使うときは、true にする
    static let enabled = false
    static let all: [Double] = [1.0, 1.25, 1.5, 2.0]
    static let baseHeight = 1080.0

    /// 倍率の文字（×1、×1.25、×1.5、×2）
    static func factor(_ scale: Double) -> String {
        let text = scale == scale.rounded() ? String(Int(scale)) : String(scale)
        return "×" + text
    }

    /// その倍率のときの、おおよその大きさ（幅、高さ）。aspect は、画面の幅 ÷ 高さ。わからないとき（0 以下）は nil
    static func size(_ scale: Double, aspect: Double) -> (width: Int, height: Int)? {
        guard aspect > 0, aspect.isFinite else { return nil }
        let height = Int((baseHeight * scale / 2).rounded()) * 2
        let width = Int((Double(height) * aspect / 2).rounded()) * 2
        return (width, height)
    }

    /// 選択肢の文字。たとえば「×1.5（約 1140×1620）」。縦横比が分からないときは、「×1.5（高さ 1620）」
    static func label(_ scale: Double, aspect: Double) -> String {
        if let size = size(scale, aspect: aspect) {
            return "\(factor(scale))（約 \(size.width)×\(size.height)）"
        }
        return "\(factor(scale))（高さ \(Int(VirtualScale.baseHeight * scale))）"
    }
}
