// gentyping writes the iPhone app's typing tables for Macs, read from the
// keyboard layouts macOS ships with UCKeyTranslate: which key presses type
// each character on a Mac whose input source matches the JetKVM's layout.
// scripts/gentyping writes the ones for PCs in the same format.
//
//	make typing
//
// A Mac can't identify the JetKVM's keyboard and treats it as ANSI, so the
// tables are read for an ANSI keyboard, the ISO key (HID 0x64) included.
import Carbon
import Foundation

let sources: [(String, String, String)] = [
    ("cs-CZ", "Čeština", "Czech"), ("da-DK", "Dansk", "Danish"), ("de-CH", "Schwiizerdütsch", "SwissGerman"),
    ("de-DE", "Deutsch", "German"), ("en-UK", "English (UK)", "British"), ("en-US", "English (US)", "US"),
    ("es-ES", "Español", "Spanish-ISO"), ("fr-CH", "Français de Suisse", "SwissFrench"), ("fr-FR", "Français", "French"),
    ("hu-HU", "Magyar", "Hungarian"), ("it-IT", "Italiano", "Italian-Pro"), ("nb-NO", "Norsk bokmål", "Norwegian"),
    ("nl-BE", "Belgisch Nederlands", "Belgian"), ("pl-PL", "Polski", "PolishPro"), ("pt-PT", "Português", "Portuguese"),
    ("ru-RU", "Русская", "Russian"), ("sl-SI", "Slovenian", "Slovenian"), ("sv-SE", "Svenska", "Swedish-Pro"),
]

/// Mac virtual key code → HID usage, for every key that types a character.
let keys: [(UInt16, Int)] = [
    (0x00, 0x04), (0x0B, 0x05), (0x08, 0x06), (0x02, 0x07), (0x0E, 0x08), (0x03, 0x09), (0x05, 0x0A), (0x04, 0x0B),
    (0x22, 0x0C), (0x26, 0x0D), (0x28, 0x0E), (0x25, 0x0F), (0x2E, 0x10), (0x2D, 0x11), (0x1F, 0x12), (0x23, 0x13),
    (0x0C, 0x14), (0x0F, 0x15), (0x01, 0x16), (0x11, 0x17), (0x20, 0x18), (0x09, 0x19), (0x0D, 0x1A), (0x07, 0x1B),
    (0x10, 0x1C), (0x06, 0x1D), (0x12, 0x1E), (0x13, 0x1F), (0x14, 0x20), (0x15, 0x21), (0x17, 0x22), (0x16, 0x23),
    (0x1A, 0x24), (0x1C, 0x25), (0x19, 0x26), (0x1D, 0x27), (0x31, 0x2C), (0x1B, 0x2D), (0x18, 0x2E), (0x21, 0x2F),
    (0x1E, 0x30), (0x2A, 0x31), (0x29, 0x33), (0x27, 0x34), (0x32, 0x35), (0x2B, 0x36), (0x2F, 0x37), (0x2C, 0x38),
    (0x0A, 0x64),
]

/// UCKeyTranslate's modifier state (EventModifiers >> 8) and the HID bits
/// (left Shift 0x02, left Option 0x04), plainest first.
let modifiers: [(UInt32, Int)] = [(0, 0), (0x02, 0x02), (0x08, 0x04), (0x0A, 0x06)]

let ansi: UInt32 = (UInt32(40)..<256).first { Int(KBGetLayoutType(Int16($0))) == kKeyboardANSI }!

func layoutData(_ name: String) -> Data {
    let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(name)"] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource], let source = list.first,
          let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
        fatalError("no keyboard layout \(name) on this Mac")
    }
    return Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
}

/// What a key types after the dead state `dead`, and the state it leaves.
func press(_ data: Data, _ key: UInt16, _ modifiers: UInt32, dead: UInt32 = 0) -> (String, UInt32) {
    data.withUnsafeBytes { raw in
        let layout = raw.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self)
        var state = dead, length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        guard UCKeyTranslate(layout, key, UInt16(kUCKeyActionDown), modifiers, ansi, 0, &state, 8, &length, &chars) == noErr else { return ("", 0) }
        // The low half is the pending dead key; the high half only names the last one.
        return (String(utf16CodeUnits: chars, count: length), state & 0xFFFF)
    }
}

func typed(_ text: String) -> String? {
    let text = text.precomposedStringWithCanonicalMapping
    guard text.unicodeScalars.count == 1, let s = text.unicodeScalars.first, s.value >= 0x20, s.value != 0x7F,
          !(0xE000...0xF8FF).contains(s.value) else { return nil }
    return text
}

var out: [String: Any] = [:]
for (code, label, name) in sources {
    let data = layoutData(name)
    var strokes: [String: [[Int]]] = [:]
    var deadKeys: [(state: UInt32, stroke: [Int])] = []
    for (state, bits) in modifiers {
        for (key, hid) in keys {
            let (text, dead) = press(data, key, state)
            if dead != 0 { deadKeys.append((dead, [hid, bits])) } else if let c = typed(text), strokes[c] == nil { strokes[c] = [[hid, bits]] }
        }
    }
    // Accented characters, and the accents alone (the dead key, then Space).
    for (dead, first) in deadKeys {
        for (state, bits) in modifiers.prefix(2) {
            for (key, hid) in keys {
                let (text, after) = press(data, key, state, dead: dead)
                if after == 0, let c = typed(text), strokes[c] == nil { strokes[c] = [first, [hid, bits]] }
            }
        }
    }
    out[code] = ["name": label, "strokes": strokes]
}
let json = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])
FileHandle.standardOutput.write(json + Data("\n".utf8))
