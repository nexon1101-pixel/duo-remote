// swiftc -parse-as-library ios/DuoRemote/AppShortcutModel.swift tests/ios/AppShortcutContractChecks.swift -o /tmp/duo-shortcut-checks && /tmp/duo-shortcut-checks
import Foundation

@main enum AppShortcutContractChecks {
    static func main() throws {
        var checks = 0
        func test(_ name: String, _ yes: Bool) { precondition(yes, name); checks += 1 }
        let target = ShortcutTarget(appID: "opaque-office", label: "Editor", windowID: 67)
        let other = ShortcutTarget(appID: "opaque-other", label: "Editor", windowID: 68)
        let invalid = ShortcutTarget(appID: "", label: "Unknown", windowID: 67)
        test("matching window", target.permits(connected: true, viewer: false, capturingWindow: true, selectedWindowID: 67))
        test("mismatched window", !target.permits(connected: true, viewer: false, capturingWindow: true, selectedWindowID: 66))
        test("no selected window", !target.permits(connected: true, viewer: false, capturingWindow: true, selectedWindowID: nil))
        test("desktop", target.permits(connected: true, viewer: false, capturingWindow: false, selectedWindowID: nil))
        test("viewer disabled", !target.permits(connected: true, viewer: true, capturingWindow: false, selectedWindowID: nil))
        test("disconnected disabled", !target.permits(connected: false, viewer: false, capturingWindow: false, selectedWindowID: nil))
        test("empty id refused", !invalid.permits(connected: true, viewer: false, capturingWindow: false, selectedWindowID: nil))
        let japanese = String(repeating: "あ", count: 171) + ".exe"
        test("175-character Windows exe is not blocked by its 517 UTF-8 bytes",
             japanese.utf8.count == 517 && ShortcutTarget.validAppID(japanese))
        test("260 scalars allowed", ShortcutTarget.validAppID(String(repeating: "a", count: 260)))
        test("261 scalars refused", !ShortcutTarget.validAppID(String(repeating: "a", count: 261)))
        test("decomposed scalars use the server's count rather than grapheme count",
             !ShortcutTarget.validAppID(String(repeating: "e\u{0301}", count: 131)))
        let save = ShortcutChord(modifiers: [0x1D], key: 0x1F)!
        let ctrlRight = ShortcutChord(modifiers: [0xE01D], key: 0x1F)!
        test("right modifiers preserved", save != ctrlRight)
        test("canonical ordering", ShortcutChord(modifiers: [0x2A,0x1D], key: 0x1F)?.modifiers == [0x1D,0x2A])
        test("same family deduplicates", ShortcutChord(modifiers: [0x1D,0xE01D], key: 0x1F) == save)
        test("unknown modifier rejected", ShortcutChord(modifiers: [0x1234], key: 0x1F) == nil)
        test("unknown key rejected", ShortcutChord(modifiers: [], key: 0x8123) == nil)
        test("no primary modifier", ShortcutChord(modifiers: [], key: 0x1D) == nil)
        test("Win-L rejected", ShortcutChord(modifiers: [0xE05C], key: 0x26) == nil)
        test("secure attention not registerable", ShortcutChord(modifiers: [0x1D,0x38], key: 0xE053) == nil)
        test("generic defaults fallback", AppShortcutProfiles().actions(for: target.appID, fallback: []).isEmpty)
        var profiles = AppShortcutProfiles()
        let item = AppShortcutAction(id: "saved", title: "保存", icon: "keyboard", chord: save)
        let second = AppShortcutAction(id: "other", title: "やり直す", icon: "keyboard", chord: save)
        test("long non-ASCII application can save and reload its actions", profiles.set([item], for: japanese)
             && profiles.actions(for: japanese, fallback: []) == [item])
        test("create", profiles.set([item], for: target.appID))
        test("app with same display label gets its own fallback", profiles.actions(for: other.appID, fallback: [second]) == [second])
        test("restore after relaunch", AppShortcutProfiles.load(try profiles.encoded()).actions(for: target.appID, fallback: []) == [item])
        test("delete last", profiles.set([], for: target.appID) && profiles.actions(for: target.appID, fallback: [item]).isEmpty)
        test("reject duplicate identities", !profiles.set([item, item], for: target.appID))
        profiles.reset(target.appID)
        test("reset restores built-ins", profiles.actions(for: target.appID, fallback: [item]) == [item])
        var malformed = item
        malformed.title = " \n"
        test("empty title rejected", !profiles.set([malformed], for: target.appID))
        test("oversized profile rejected", !profiles.set(Array(repeating: item, count: 25), for: target.appID))
        test("invalid stored chord rejected", (try? JSONDecoder().decode(ShortcutChord.self, from: Data(#"{"key":38,"modifiers":[57435]}"#.utf8))) == nil)
        func k(_ hid: Int, _ scan: Int?, _ families: Set<Int> = []) -> ShortcutRecording.Key { .init(hid: hid, scan: scan, modifierFamilies: families) }
        var r = ShortcutRecording()
        test("modifier alone waits", r.begin([k(0xe4,0xe01d)]) == .waiting)
        test("real-key recorded", r.begin([k(0x16,0x1f)]) == .captured(ctrlRight))
        test("dismiss after a successful record does not replace it with cancellation", !r.cancel())
        test("held-key repeat cannot replace first capture", r.begin([k(0x18,0x16)]) == .waiting)
        r = ShortcutRecording()
        test("one sample-set unordered modifier and main", r.begin([k(0x16,0x1f),k(0xe0,0x1d)]) == .captured(save))
        r = ShortcutRecording()
        test("held modifier from OS flags", r.begin([k(0x16,0x1f,[0])]) == .captured(save))
        r = ShortcutRecording()
        _ = r.begin([k(0xe0,0x1d)])
        r.end(hid: 0xe0)
        test("modifier release before main", r.begin([k(0x16,0x1f)]) == .captured(ShortcutChord(modifiers: [], key: 0x1f)!))
        r = ShortcutRecording()
        _ = r.begin([k(0xe0,0x1d)])
        test("aborted live record asks UI to stop listening", r.cancel())
        test("focus loss/dismantle notify exactly once", !r.cancel())
        test("focus/gesture cancellation stops recording", r.begin([k(0x16,0x1f)]) == .waiting)
        r = ShortcutRecording()
        test("unsupported key cannot silently be registered as different chord", r.begin([k(0x90,nil)]) == .invalid)
        r = ShortcutRecording()
        test("ambiguous simultaneous primary keys are not silently reinterpreted", r.begin([k(0x16,0x1f),k(0x18,0x16)]) == .invalid)
        print("App shortcut profiles, target fencing and recording: \(checks) PASS")
    }
}
