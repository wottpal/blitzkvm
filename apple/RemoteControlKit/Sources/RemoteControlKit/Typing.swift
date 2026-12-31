import Foundation

/// The remote computer's operating system, as far as keys go.
public enum RemoteSystem: String, CaseIterable, Codable, Sendable {
    case mac, pc
}

/// One key press that takes part in typing a character: a USB HID usage and
/// the modifiers held with it.
public struct Stroke: Hashable, Sendable {
    public var usage: UInt8
    public var modifiers: Modifiers

    public init(_ usage: UInt8, _ modifiers: Modifiers = []) {
        self.usage = usage
        self.modifiers = modifiers
    }
}

/// HID modifier bits.
public struct Modifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let control = Modifiers(rawValue: 0x01)
    public static let shift = Modifiers(rawValue: 0x02)
    /// Option on a Mac, Alt on a PC.
    public static let option = Modifiers(rawValue: 0x04)
    /// Command on a Mac, the Windows key on a PC.
    public static let command = Modifiers(rawValue: 0x08)
    /// AltGr on a PC.
    public static let rightOption = Modifiers(rawValue: 0x40)

    /// The HID usages of the keys, in the order to press them.
    public var usages: [UInt8] { (0..<8).filter { rawValue & (1 << $0) != 0 }.map { 0xE0 + $0 } }
}

/// How a computer with a given keyboard layout types each character. The
/// tables are generated (make typing): a Mac and a PC put many characters of
/// one layout on different keys.
public struct TypingTable: Sendable {
    /// The JetKVM's layout code, e.g. "de-DE".
    public let layout: String
    public let name: String
    private let strokes: [Character: [Stroke]]
    /// What a key types plain, with Shift, with Option (AltGr), with both.
    private let legends: [Stroke: Character]

    public static let fallback = "en-US"

    /// The table for a layout, or the American one.
    public static func table(layout: String?, system: RemoteSystem) -> TypingTable {
        let tables = system == .mac ? mac : pc
        return layout.flatMap { tables[$0] } ?? tables[fallback]!
    }

    public static func layouts(system: RemoteSystem) -> [TypingTable] {
        (system == .mac ? mac : pc).values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private static let mac = load("typing-mac"), pc = load("typing-pc")

    private struct Entry: Decodable {
        var name: String
        var strokes: [String: [[UInt8]]]
    }

    private static func load(_ file: String) -> [String: TypingTable] {
        guard let url = Bundle.module.url(forResource: file, withExtension: "json"), let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            preconditionFailure("\(file).json is missing or damaged")
        }
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.key, TypingTable(layout: $0.key, entry: $0.value)) })
    }

    private init(layout: String, entry: Entry) {
        self.layout = layout
        name = entry.name
        var strokes: [Character: [Stroke]] = [:], legends: [Stroke: Character] = [:]
        for (text, keys) in entry.strokes {
            guard let c = text.first, text.count == 1 else { continue }
            let presses = keys.map { Stroke($0[0], Modifiers(rawValue: $0[1])) }
            strokes[c] = presses
            // A dead key shows its accent: typed alone, that's the key and
            // then Space.
            let own = presses.count == 1 || (presses.count == 2 && presses[1] == Stroke(HID.space))
            if own, c != " " { legends[presses[0]] = c }
        }
        self.strokes = strokes
        self.legends = legends
    }

    /// The key presses that type `c`, nil when the layout can't.
    public func strokes(for c: Character) -> [Stroke]? {
        switch c {
        case "\n", "\r", "\r\n": return [Stroke(HID.returnKey)]
        case "\t": return [Stroke(HID.tab)]
        default: break
        }
        if let found = strokes[c] ?? strokes[Character(String(c).precomposedStringWithCanonicalMapping)] { return found }
        // What a phone's keyboard and dictation write where a computer's
        // keyboard has a plain character.
        guard let plain = Self.plain[c] else { return nil }
        let all = plain.map { strokes[$0] }
        return all.contains { $0 == nil } ? nil : all.flatMap { $0! }
    }

    /// How many characters the remote computer gets for `c`: none for one it
    /// has no keys for, three for "…" on a PC.
    public func typedLength(of c: Character) -> Int {
        guard strokes(for: c) != nil else { return 0 }
        if strokes[c] != nil || strokes[Character(String(c).precomposedStringWithCanonicalMapping)] != nil { return 1 }
        return Self.plain[c]?.count ?? 1
    }

    private static let plain: [Character: String] = [
        "\u{2018}": "'", "\u{2019}": "'", "\u{201A}": "'", "\u{201C}": "\"", "\u{201D}": "\"", "\u{201E}": "\"",
        "\u{2013}": "-", "\u{2014}": "-", "\u{2026}": "...", "\u{A0}": " ", "\u{202F}": " ", "\u{2009}": " ",
    ]

    /// The key presses for `text`, and the characters that can't be typed.
    public func strokes(for text: String) -> (strokes: [Stroke], missing: [Character]) {
        var out: [Stroke] = [], missing: [Character] = []
        for c in text {
            if let s = strokes(for: c) { out += s } else if !missing.contains(c) { missing.append(c) }
        }
        return (out, missing)
    }

    /// What's printed on a key: what it types with `modifiers` held.
    public func legend(_ usage: UInt8, _ modifiers: Modifiers = []) -> Character? { legends[Stroke(usage, modifiers)] }
}

/// USB HID keyboard usages the app names.
public enum HID {
    public static let returnKey: UInt8 = 0x28, escape: UInt8 = 0x29, backspace: UInt8 = 0x2A, tab: UInt8 = 0x2B, space: UInt8 = 0x2C
    public static let capsLock: UInt8 = 0x39, f1: UInt8 = 0x3A, printScreen: UInt8 = 0x46, insert: UInt8 = 0x49
    public static let home: UInt8 = 0x4A, pageUp: UInt8 = 0x4B, delete: UInt8 = 0x4C, end: UInt8 = 0x4D, pageDown: UInt8 = 0x4E
    public static let right: UInt8 = 0x4F, left: UInt8 = 0x50, down: UInt8 = 0x51, up: UInt8 = 0x52

    /// F1 to F24.
    public static func function(_ n: Int) -> UInt8 { UInt8(n <= 12 ? 0x39 + n : 0x68 + n - 13) }
}

/// What changed between two states of a text field, as a remote computer is
/// told: characters to delete from the end, then text to type. Covers
/// typing, Delete, autocorrection and dictation, which rewrite what stands
/// before the cursor.
public struct TextEdit: Equatable, Sendable {
    public var deletions: Int
    public var insertion: String

    public init(deletions: Int, insertion: String) {
        self.deletions = deletions
        self.insertion = insertion
    }

    public init(from old: String, to new: String) {
        let common = zip(old, new).prefix { $0 == $1 }.count
        deletions = old.count - common
        insertion = String(new.dropFirst(common))
    }

    public var isEmpty: Bool { deletions == 0 && insertion.isEmpty }
}
