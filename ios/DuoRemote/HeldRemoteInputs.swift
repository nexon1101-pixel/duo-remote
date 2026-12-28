import Foundation

/// 接続中に送った物理キー/仮想キー/マウスボタン。リピート down は1件だけ覚える。
/// 境界で個別の up に戻せるので、release_inputs を知らない旧サーバーでも使える。
struct HeldRemoteInputs {
    private enum Held: Hashable {
        case scan(Int), virtual(Int), mouse(String)
        var release: [String: Any] {
            switch self {
            case .scan(let code): ["t": "key", "sc": code, "d": "up"]
            case .virtual(let key): ["t": "key", "vk": key, "d": "up"]
            case .mouse(let button): ["t": "button", "b": button, "d": "up"]
            }
        }
    }
    private var held: [Held] = []

    mutating func record(_ message: [String: Any]) {
        let input: Held?
        switch message["t"] as? String {
        case "key":
            if let sc = message["sc"] as? Int { input = .scan(sc) }
            else if let vk = message["vk"] as? Int { input = .virtual(vk) }
            else { input = nil }
        case "button":
            input = (message["b"] as? String).map { .mouse($0) }
        default:
            return
        }
        guard let input else { return }
        switch message["d"] as? String {
        case "down":
            if !held.contains(input) { held.append(input) }
        case "up":
            held.removeAll { $0 == input }
        default:
            break
        }
    }

    mutating func takeReleases() -> [[String: Any]] {
        let releases = held.reversed().map(\.release)
        held.removeAll()
        return releases
    }
}
