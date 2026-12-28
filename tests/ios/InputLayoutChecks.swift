// swiftc -parse-as-library ios/DuoRemote/PostureLayout.swift ios/DuoRemote/HeldRemoteInputs.swift tests/ios/InputLayoutChecks.swift -o /tmp/duo-layout-check && /tmp/duo-layout-check
import Foundation

@main struct InputLayoutChecks {
    static func main() {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            guard condition() else { fatalError("FAIL " + name) }
            count += 1
            print("PASS " + name)
        }

        let portrait = DuoPosture.resolve(closed: false, tabletop: false, width: 620, height: 890)
        let landscape = DuoPosture.resolve(closed: false, tabletop: false, width: 890, height: 620)
        let cover = DuoPosture.resolve(closed: true, tabletop: false, width: 450, height: 680)
        let tabletop = DuoPosture.resolve(closed: false, tabletop: true, width: 890, height: 620)
        check(portrait == .portrait, "内画面縦")
        check(landscape == .landscape, "内画面横")
        check(cover == .cover && !cover.supportsGameLayout, "外画面にゲーム配置を出さない")
        check(tabletop == .tabletop && tabletop.supportsGameLayout, "半開き優先")
        check(DuoPosture.resolve(closed: true, tabletop: true, width: 620, height: 890) == .cover, "曖昧な折り状態で外画面を優先")
        check(portrait.portraitSplit(width: 620, height: 890) == 356, "縦持ち最低映像40%")
        check(portrait.portraitSplit(width: 500, height: 510) == 281.25, "横長映像の幅に合わせる")
        check(portrait.portraitSplit(width: 500, height: 500) == 281.25, "正方形でも安定")
        check(portrait.portraitSplit(width: 0, height: 0) == nil, "未確定ジオメトリを使わない")
        check(cover.portraitSplit(width: 450, height: 680) == nil, "カバーには固定下段を作らない")

        var ledger = HeldRemoteInputs()
        ledger.record(["t": "key", "sc": 0x1D, "d": "down"])
        ledger.record(["t": "key", "sc": 0x1D, "d": "down"])
        ledger.record(["t": "key", "sc": 0xE048, "vk": 38, "d": "down"])
        ledger.record(["t": "button", "b": "left", "d": "down"])
        ledger.record(["t": "key", "vk": 17, "d": "down"])
        ledger.record(["t": "key", "vk": 17, "d": "up"])
        ledger.record(["t": "move", "dx": 12])
        let up = ledger.takeReleases()
        check(up.count == 3, "キーリピートは押下1件、既に離したキーは残らない")
        check(up.first?["b"] as? String == "left", "クリックを先に離す")
        check(up[1]["sc"] as? Int == 0xE048 && up[1]["vk"] == nil, "拡張スキャンコードを保持")
        check(up.last?["sc"] as? Int == 0x1D, "修飾キーを最後に離す")
        check(up.allSatisfy { $0["d"] as? String == "up" }, "境界から新しい押下を送らない")
        check(ledger.takeReleases().isEmpty, "二度解放しても残らない")
        ledger.record(["t":"key","vk": 13,"d":"down"])
        check(ledger.takeReleases().first?["vk"] as? Int == 13, "境界後の新しい入力")
        print("RESULT \(count) PASS / 0 FAIL")
    }
}
