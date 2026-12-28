import Foundation

/// Only the opaque application identity is persisted. HWND belongs to this activation,
/// not to the saved profile; captions and window IDs are never used as a profile key.
struct ShortcutTarget: Hashable, Identifiable {
    let appID: String
    let label: String
    let windowID: Int
    var id: String { appID }

    /// Match Python len(app_id): Unicode scalars, not UTF-8 bytes or grapheme clusters.
    static func validAppID(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.count <= 260
    }

    func permits(connected: Bool, viewer: Bool, capturingWindow: Bool, selectedWindowID: Int?) -> Bool {
        connected && !viewer && Self.validAppID(appID) && windowID > 0
            && (!capturingWindow || selectedWindowID == windowID)
    }
}

struct ShortcutChord: Hashable, Codable {
    static let modifierGroups = [[0x1D, 0xE01D], [0x2A, 0x36], [0x38, 0xE038], [0xE05B, 0xE05C]]
    static let modifierNames = ["Ctrl", "Shift", "Alt", "Win"]
    let modifiers: [Int]
    let key: Int

    static func group(of code: Int) -> Int? { modifierGroups.firstIndex { $0.contains(code) } }
    static func isKey(_ code: Int) -> Bool {
        let byte = code & 0xFF
        return ((1...0x7F).contains(byte) && (code == byte || code == (0xE000 | byte))) && group(of: code) == nil
    }

    init?(modifiers: [Int], key: Int) {
        guard Self.isKey(key), modifiers.count <= 8, modifiers.allSatisfy({ Self.group(of: $0) != nil }) else { return nil }
        // Keep the incoming side, but send at most one key per modifier family.
        let sorted = Self.modifierGroups.compactMap { group in group.first(where: modifiers.contains) }
        let has = { (index: Int) in sorted.contains { Self.modifierGroups[index].contains($0) } }
        guard !(key == 0x26 && has(3)), !(key == 0xE053 && has(0) && has(2)) else { return nil }
        self.modifiers = sorted
        self.key = key
    }

    private enum CodingKeys: String, CodingKey { case modifiers, key }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mods = try c.decode([Int].self, forKey: .modifiers)
        guard let value = try Self(modifiers: mods, key: c.decode(Int.self, forKey: .key)) else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: c, debugDescription: "Invalid shortcut")
        }
        self = value
    }
}

struct AppShortcutAction: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    var icon: String
    var chord: ShortcutChord

    func valid() -> Bool {
        !id.isEmpty && id.utf8.count <= 80 && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && title.count <= 48 && !icon.isEmpty && icon.utf8.count <= 100
    }
}

/// Nil profile = built-in presets. An intentionally empty profile is not reset.
struct AppShortcutProfiles: Codable {
    static let storageKey = "duo.appShortcutProfiles.v1"
    static let limit = 24
    private var apps: [String: [AppShortcutAction]] = [:]

    init() {}
    static func load(_ data: Data) -> Self { (try? JSONDecoder().decode(Self.self, from: data)) ?? Self() }
    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    func actions(for appID: String, fallback: [AppShortcutAction]) -> [AppShortcutAction] {
        apps[appID] ?? fallback
    }

    @discardableResult
    mutating func set(_ actions: [AppShortcutAction], for appID: String) -> Bool {
        guard ShortcutTarget.validAppID(appID), actions.count <= Self.limit,
              actions.allSatisfy({ $0.valid() }), Set(actions.map(\.id)).count == actions.count else { return false }
        apps[appID] = actions
        return true
    }
    mutating func reset(_ appID: String) { apps.removeValue(forKey: appID) }
}

/// One activation of Record. Key collection exists only while the recorder is visible;
/// there is no network path and no key history. Physical flags fill gaps if a
/// modifier was already held when the view became first responder.
struct ShortcutRecording {
    struct Key {
        let hid: Int
        let scan: Int?
        let modifierFamilies: Set<Int>
    }
    enum Outcome: Equatable { case waiting, captured(ShortcutChord), invalid }
    private var held: [Int: Int] = [:]
    private var finished = false

    mutating func begin(_ keys: [Key]) -> Outcome {
        guard !finished else { return .waiting }
        for key in keys {
            if let code = key.scan, ShortcutChord.group(of: code) != nil { held[key.hid] = code }
        }
        let mains = keys.filter { !(0xE0...0xE7).contains($0.hid) }
        guard let main = mains.first else { return .waiting }
        finished = true
        guard mains.count == 1, let sc = main.scan else { return .invalid }
        var mods = Array(Set(held.values))
        for family in main.modifierFamilies where ShortcutChord.modifierGroups.indices.contains(family) {
            if !mods.contains(where: { ShortcutChord.group(of: $0) == family }) {
                mods.append(ShortcutChord.modifierGroups[family][0])
            }
        }
        guard let chord = ShortcutChord(modifiers: mods, key: sc) else { return .invalid }
        return .captured(chord)
    }
    mutating func end(hid: Int) { held.removeValue(forKey: hid) }
    /// A single terminal event: a lost first responder must end the visible recording,
    /// but dismantling after successful capture must not turn success into a cancellation.
    @discardableResult mutating func cancel() -> Bool {
        guard !finished else { return false }
        held.removeAll()
        finished = true
        return true
    }
}
