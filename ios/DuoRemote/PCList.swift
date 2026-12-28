import SwiftUI

/// つなぐ PC 1台分の接続先
struct PCProfile: Equatable {
    /// 同じ PC かを見分ける印（UpSnap の機器の ID、または "manual"）
    var id = "manual"
    var name = ""
    /// 自宅のホスト
    var host = ""
    /// 外出先（Tailscale）のホスト
    var hostRemote = ""
    var port = "8765"
}

/// UpSnap の機器ごとに、端末に覚えておく接続の設定。トークンは、キーチェーンにしまう
struct DeviceSettings: Codable, Equatable {
    var hostRemote = ""
    var port = "8765"
}

enum DeviceSettingsStore {
    private static let key = "upsnapDeviceSettings"

    static func load(_ id: String) -> DeviceSettings {
        all()[id] ?? DeviceSettings()
    }

    static func save(_ settings: DeviceSettings, token: String, id: String) {
        var map = all()
        map[id] = settings
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
        Keychain.save("token.\(id)", token)
    }

    static func token(_ id: String) -> String {
        Keychain.load("token.\(id)") ?? ""
    }

    private static func all() -> [String: DeviceSettings] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: DeviceSettings].self, from: data) else { return [:] }
        return map
    }
}

/// 接続の画面の上の部分。「UpSnap」と「手入力」のタブで分ける
struct PCListSection: View {
    /// つなぐ PC と、そのトークン。つなぐ処理は、呼ぶ側が持つ
    let connect: (PCProfile, String) -> Void

    private enum Tab: String { case upsnap, manual }
    @AppStorage("connectTab") private var tabRaw = Tab.upsnap.rawValue

    private var tab: Binding<Tab> {
        Binding(get: { Tab(rawValue: tabRaw) ?? .upsnap }, set: { tabRaw = $0.rawValue })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("接続の方法", selection: tab) {
                Text("UpSnap").tag(Tab.upsnap)
                Text("手入力").tag(Tab.manual)
            }
            .pickerStyle(.segmented)

            switch tab.wrappedValue {
            case .upsnap: UpSnapTab(connect: connect)
            case .manual: ManualTab(connect: connect)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 手入力

private struct ManualTab: View {
    @EnvironmentObject private var session: RemoteSession
    let connect: (PCProfile, String) -> Void

    @AppStorage("host") private var host = ""
    @AppStorage("hostRemote") private var hostRemote = ""
    @AppStorage("port") private var port = "8765"
    @State private var token = ""
    @State private var showToken = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                row("server.rack") {
                    TextField("自宅のホスト（例: 192.168.1.10）", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(1)
                }
                Divider().overlay(Color.white.opacity(0.1))
                row("globe") {
                    TextField("外出先のホスト（Tailscale・任意）", text: $hostRemote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(1)
                }
                Divider().overlay(Color.white.opacity(0.1))
                row("number") {
                    TextField("ポート", text: $port)
                        .keyboardType(.numberPad)
                }
                Divider().overlay(Color.white.opacity(0.1))
                row("key.fill") {
                    Group {
                        if showToken {
                            TextField("トークン", text: $token)
                        } else {
                            SecureField("トークン", text: $token)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .font(.body.monospaced())
                    Button {
                        showToken.toggle()
                    } label: {
                        Image(systemName: showToken ? "eye.slash" : "eye").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showToken ? "トークンを非表示" : "トークンを表示")
                }
            }
            .padding(16)
            .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))

            Button {
                let cleanedToken = ContentView.cleaned(token)
                Keychain.save("token", cleanedToken)
                var profile = PCProfile()
                profile.host = ContentView.cleaned(host)
                profile.hostRemote = ContentView.cleaned(hostRemote)
                profile.port = ContentView.cleaned(port)
                host = profile.host
                hostRemote = profile.hostRemote
                port = profile.port
                connect(profile, cleanedToken)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bolt.horizontal.fill")
                    Text("接続")
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .glassButton(prominent: true)
            .controlSize(.large)
            .disabled((host.isEmpty && hostRemote.isEmpty) || token.isEmpty || session.state == .connecting)
        }
        .onAppear { token = Keychain.load("token") ?? "" }
    }

    private func row<Content: View>(_ icon: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
            content()
        }
    }
}

// MARK: - UpSnap

private struct UpSnapTab: View {
    @EnvironmentObject private var session: RemoteSession
    let connect: (PCProfile, String) -> Void

    /// 自宅（LAN）の UpSnap のアドレス
    @AppStorage("upsnapURL") private var url = ""
    /// 外出先（Tailscale）の UpSnap のアドレス。省略できる
    @AppStorage("upsnapURLRemote") private var urlRemote = ""
    /// 前回つながったアドレス（0: 自宅、1: 外出先）。次は、こちらから試す
    @AppStorage("upsnapLastIndex") private var lastIndex = 0
    @AppStorage("upsnapEmail") private var email = ""
    @State private var password = ""
    /// ログインできた設定。これがあるときは、機器の一覧を出す
    @AppStorage("upsnapLoggedIn") private var loggedIn = false

    @State private var devices: [WakeOnLAN.UpSnapDevice] = []
    @State private var loaded = false
    /// PC がオンのときの、サーバー（8765 番）につながるか。機器の ID ごと
    @State private var serverReachable: [String: Bool] = [:]
    @State private var message: String?
    @State private var loggingIn = false
    /// いまつながっているアドレス（0: 自宅、1: 外出先）
    @State private var activeIndex: Int?

    @StateObject private var waker = PCWaker()
    @State private var wakingID: String?
    @State private var editing: WakeOnLAN.UpSnapDevice?
    /// 確認中の電源の操作
    @State private var pendingPower: PowerRequest?
    @State private var powerNotice: String?

    struct PowerRequest: Identifiable {
        let device: WakeOnLAN.UpSnapDevice
        let action: String
        var id: String { device.id + action }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if loggedIn {
                deviceList
            } else {
                loginForm
            }
        }
        .onAppear { password = Keychain.load("upsnapPassword") ?? "" }
        .confirmationDialog(
            powerTitle, isPresented: Binding(get: { pendingPower != nil }, set: { if !$0 { pendingPower = nil } }),
            titleVisibility: .visible, presenting: pendingPower
        ) { request in
            Button(Self.powerLabel(request.action)) { runPower(request, force: false) }
            if request.action != "sleep" {
                Button("強制的に\(Self.powerLabel(request.action))", role: .destructive) { runPower(request, force: true) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: { request in
            if request.action != "sleep" {
                Text("保存していない作業があると、アプリが止めることがあります。強制的に実行すると、保存していない内容は失われます。")
            }
        }
        .sheet(item: $editing) { device in
            DeviceSettingsSheet(device: device)
        }
        // ログインしている間、画面が出ている6秒おきに、一覧を読み直す
        .task(id: loggedIn) {
            guard loggedIn else { return }
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(nanoseconds: 6_000_000_000)
            }
        }
    }

    // MARK: ログイン

    private var loginForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                field("house") {
                    TextField("自宅のアドレス（例: 192.168.1.20:8090）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(1)
                }
                Divider().overlay(Color.white.opacity(0.1))
                field("globe") {
                    TextField("外出先のアドレス（Tailscale・任意）", text: $urlRemote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(1)
                }
                Divider().overlay(Color.white.opacity(0.1))
                field("envelope") {
                    TextField("メールアドレス", text: $email)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.emailAddress)
                }
                Divider().overlay(Color.white.opacity(0.1))
                field("lock") {
                    SecureField("パスワード", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .padding(16)
            .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))

            Button {
                Task { await login() }
            } label: {
                HStack(spacing: 10) {
                    if loggingIn { ProgressView().tint(.white) } else { Image(systemName: "person.crop.circle") }
                    Text(loggingIn ? "ログイン中…" : "ログイン")
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .glassButton(prominent: true)
            .controlSize(.large)
            .disabled((url.isEmpty && urlRemote.isEmpty) || email.isEmpty || password.isEmpty || loggingIn)

            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Text("UpSnap にログインすると、PC の一覧と状態が表示されます。外出先では Tailscale をオンにしてください。パスワードは、この iPhone のキーチェーンに保存されます。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func login() async {
        loggingIn = true
        defer { loggingIn = false }
        url = ContentView.cleaned(url)
        urlRemote = ContentView.cleaned(urlRemote)
        email = ContentView.cleaned(email)
        guard let base = await resolveBase() else {
            message = "UpSnap に接続できません。アドレスを確認してください。外出先では Tailscale をオンにしてください。"
            return
        }
        do {
            devices = try await WakeOnLAN.upsnapDeviceList(baseURL: base, email: email, password: password)
            Keychain.save("upsnapPassword", password)
            loaded = true
            message = nil
            loggedIn = true
        } catch {
            message = WakeOnLAN.message(for: error)
        }
    }

    /// 自宅と外出先のアドレスを、前回つながった方から試し、つながった方を返す
    private func resolveBase() async -> String? {
        let all = [url, urlRemote]
        let first = lastIndex == 1 ? 1 : 0
        for index in [first, 1 - first] where !all[index].isEmpty {
            if await WakeOnLAN.upsnapReachable(all[index]) {
                lastIndex = index
                activeIndex = index
                return all[index]
            }
        }
        activeIndex = nil
        return nil
    }

    private var activeBase: String? {
        guard let activeIndex else { return nil }
        let value = activeIndex == 0 ? url : urlRemote
        return value.isEmpty ? nil : value
    }

    private func logout() {
        waker.cancel()
        wakingID = nil
        Keychain.save("upsnapPassword", "")
        password = ""
        devices = []
        loaded = false
        activeIndex = nil
        loggedIn = false
    }

    // MARK: 機器の一覧

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                if devices.isEmpty {
                    Text(loaded ? "UpSnap に登録された PC がありません" : "読み込み中…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { Divider().overlay(Color.white.opacity(0.1)) }
                        deviceRow(device)
                    }
                }
                Divider().overlay(Color.white.opacity(0.1))
                HStack {
                    Text("\(email)（\(activeIndex == 1 ? "外出先" : activeIndex == 0 ? "自宅" : "未接続")）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("ログアウト", role: .destructive) { logout() }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                }
                .padding(16)
            }
            .glass(in: RoundedRectangle(cornerRadius: UIMetrics.panelRadius, style: .continuous))

            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if let powerNotice {
                Text(powerNotice).font(.footnote).foregroundStyle(.secondary)
            }
            if !waker.detail.isEmpty {
                Text(waker.detail).font(.footnote).foregroundStyle(.secondary)
            }
            if case .failed(let failure) = waker.phase {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func deviceRow(_ device: WakeOnLAN.UpSnapDevice) -> some View {
        let isWaking = wakingID == device.id && waker.isBusy
        let isOnline = device.status == "online"
        return HStack(spacing: 12) {
            Button {
                tap(device)
            } label: {
                HStack(spacing: 12) {
                    Circle()
                        .fill(serverDown(device) ? Color.orange : dotColor(device.status))
                        .frame(width: 12, height: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(isWaking ? "起動中…" : (serverDown(device) ? "オン・サーバーに接続できません" : statusText(device.status)))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if isWaking {
                        ProgressView()
                    } else {
                        Text(isOnline ? "接続" : "電源を入れる")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isOnline ? Color.accentColor : Color.orange)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.state == .connecting || (waker.isBusy && !isWaking))

            if isWaking {
                Button("やめる") { waker.cancel(); wakingID = nil }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
            } else {
                Menu {
                    Button("接続の設定", systemImage: "slider.horizontal.3") { editing = device }
                    if device.status == "online" {
                        Divider()
                        Button("スリープ", systemImage: "moon") { askPower(device, "sleep") }
                        Button("再起動", systemImage: "arrow.clockwise") { askPower(device, "restart") }
                        Button("シャットダウン", systemImage: "power") { askPower(device, "shutdown") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                }
                .accessibilityLabel("\(device.name)のメニュー")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func serverDown(_ device: WakeOnLAN.UpSnapDevice) -> Bool {
        device.status == "online" && serverReachable[device.id] == false
    }

    private func dotColor(_ status: String) -> Color {
        switch status {
        case "online": return .green
        case "offline": return .gray
        case "pending": return .orange
        default: return Color.gray.opacity(0.4)
        }
    }

    private func statusText(_ status: String) -> String {
        switch status {
        case "online": return "オン"
        case "offline": return "オフ"
        case "pending": return "起動中"
        default: return "状態不明"
        }
    }

    // MARK: 動き

    private static func powerLabel(_ action: String) -> String {
        switch action {
        case "sleep": return "スリープ"
        case "restart": return "再起動"
        default: return "シャットダウン"
        }
    }

    private var powerTitle: String {
        guard let request = pendingPower else { return "" }
        return "\(request.device.name)を\(Self.powerLabel(request.action))しますか？"
    }

    private func askPower(_ device: WakeOnLAN.UpSnapDevice, _ action: String) {
        // トークンがないと、サーバーに接続できない。先に、設定を開く
        if DeviceSettingsStore.token(device.id).isEmpty {
            editing = device
            return
        }
        pendingPower = PowerRequest(device: device, action: action)
    }

    private func runPower(_ request: PowerRequest, force: Bool) {
        let settings = DeviceSettingsStore.load(request.device.id)
        let token = DeviceSettingsStore.token(request.device.id)
        let hosts = [request.device.ip, settings.hostRemote].filter { !$0.isEmpty }
        let label = Self.powerLabel(request.action)
        powerNotice = "\(label)を送信しています…"
        Task {
            do {
                try await PowerClient.send(hosts: hosts, port: Int(settings.port) ?? 8765, token: token,
                                           action: request.action, force: force)
                powerNotice = "\(request.device.name)を\(label)します"
            } catch {
                powerNotice = "\(label)できませんでした（\(WakeOnLAN.message(for: error))）"
            }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            powerNotice = nil
        }
    }

    private func profile(for device: WakeOnLAN.UpSnapDevice) -> PCProfile {
        let settings = DeviceSettingsStore.load(device.id)
        return PCProfile(id: device.id, name: device.name, host: device.ip,
                         hostRemote: settings.hostRemote, port: settings.port)
    }

    private func tap(_ device: WakeOnLAN.UpSnapDevice) {
        let token = DeviceSettingsStore.token(device.id)
        if token.isEmpty {
            // 初めてのときは、トークンを聞く
            editing = device
            return
        }
        let pc = profile(for: device)
        if device.status == "online" {
            connect(pc, token)
        } else {
            wake(device, pc: pc, token: token)
        }
    }

    private func wake(_ device: WakeOnLAN.UpSnapDevice, pc: PCProfile, token: String) {
        wakingID = device.id
        let config = PCWaker.Config(
            mac: "", broadcast: "",
            upsnapURL: ContentView.cleaned(activeBase ?? url),
            upsnapEmail: ContentView.cleaned(email),
            upsnapPassword: password,
            deviceIP: device.ip,
            hosts: [pc.host, pc.hostRemote].filter { !$0.isEmpty },
            port: Int(pc.port) ?? 8765)
        waker.wake(config) {
            wakingID = nil
            connect(pc, token)
        }
    }

    private func reload() async {
        do {
            if activeBase == nil, await resolveBase() == nil {
                throw WakeOnLAN.WakeError.upsnap("UpSnap に接続できません")
            }
            do {
                devices = try await fetchDevices()
            } catch {
                // つながるアドレスが変わったかもしれない（家を出た、など）。選び直して、もう一度読む
                guard await resolveBase() != nil else { throw error }
                devices = try await fetchDevices()
            }
            if Task.isCancelled { return }
            message = nil
            await probeServers()
        } catch {
            if Task.isCancelled { return }
            message = "UpSnap から取得できません（\(WakeOnLAN.message(for: error))）"
        }
        loaded = true
    }

    /// オンの PC について、サーバーにつながるか、自宅と外出先のホストで試す
    private func probeServers() async {
        let targets = devices.filter { $0.status == "online" }
        var result: [String: Bool] = [:]
        await withTaskGroup(of: (String, Bool).self) { group in
            for device in targets {
                let settings = DeviceSettingsStore.load(device.id)
                let hosts = [device.ip, settings.hostRemote].filter { !$0.isEmpty }
                let port = Int(settings.port) ?? 8765
                group.addTask {
                    for host in hosts {
                        if await WakeOnLAN.isReachable(host: host, port: port) {
                            return (device.id, true)
                        }
                    }
                    return (device.id, false)
                }
            }
            for await (id, reachable) in group { result[id] = reachable }
        }
        if Task.isCancelled { return }
        serverReachable = result
    }

    private func fetchDevices() async throws -> [WakeOnLAN.UpSnapDevice] {
        try await WakeOnLAN.upsnapDeviceList(
            baseURL: ContentView.cleaned(activeBase ?? url),
            email: ContentView.cleaned(email), password: password)
    }

    private func field<Content: View>(_ icon: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
            content()
        }
    }
}

/// UpSnap の機器 1台の、接続の設定（トークン、外出先のホスト、ポート）
private struct DeviceSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let device: WakeOnLAN.UpSnapDevice

    @State private var settings: DeviceSettings
    @State private var token: String
    @State private var showToken = false

    init(device: WakeOnLAN.UpSnapDevice) {
        self.device = device
        _settings = State(initialValue: DeviceSettingsStore.load(device.id))
        _token = State(initialValue: DeviceSettingsStore.token(device.id))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("自宅のホスト")
                        Spacer()
                        Text(device.ip).foregroundStyle(.secondary)
                    }
                    TextField("外出先のホスト（Tailscale・任意）", text: $settings.hostRemote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .lineLimit(1)
                    TextField("ポート", text: $settings.port)
                        .keyboardType(.numberPad)
                    HStack {
                        Group {
                            if showToken {
                                TextField("トークン", text: $token)
                            } else {
                                SecureField("トークン", text: $token)
                            }
                        }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .font(.body.monospaced())
                        Button {
                            showToken.toggle()
                        } label: {
                            Image(systemName: showToken ? "eye.slash" : "eye").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                } footer: {
                    Text("自宅のホストは、UpSnap に登録した IP アドレスです。外出先では、Tailscale のアドレスに接続します。トークンは、この iPhone のキーチェーンに保存されます。")
                }
            }
            .navigationTitle(device.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var saved = settings
                        saved.hostRemote = ContentView.cleaned(saved.hostRemote)
                        let port = ContentView.cleaned(saved.port)
                        saved.port = port.isEmpty ? "8765" : port
                        DeviceSettingsStore.save(saved, token: ContentView.cleaned(token), id: device.id)
                        dismiss()
                    }
                }
            }
        }
    }
}
