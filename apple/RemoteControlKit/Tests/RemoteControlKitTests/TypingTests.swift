import Testing
@testable import RemoteControlKit

@Suite struct TypingTests {
    let german = TypingTable.table(layout: "de-DE", system: .mac)
    let germanPC = TypingTable.table(layout: "de-DE", system: .pc)
    let american = TypingTable.table(layout: "en-US", system: .mac)

    @Test func sameLayoutDifferentKeysOnMacAndPC() {
        // Option-L on a German Mac, AltGr-Q on a German PC.
        #expect(german.strokes(for: Character("@")) == [Stroke(0x0F, .option)])
        #expect(germanPC.strokes(for: Character("@")) == [Stroke(0x14, .rightOption)])
        #expect(american.strokes(for: Character("@")) == [Stroke(0x1F, .shift)])
    }

    @Test func deadKeys() {
        #expect(german.strokes(for: Character("é")) == [Stroke(0x2E), Stroke(0x08)])
        #expect(german.strokes(for: Character("~")) == [Stroke(0x11, .option), Stroke(HID.space)])
        // Decomposed, as some keyboards send it.
        #expect(german.strokes(for: Character("e\u{301}")) == [Stroke(0x2E), Stroke(0x08)])
    }

    @Test(arguments: ["de-DE", "en-US", "en-UK", "fr-FR", "es-ES", "it-IT", "sv-SE"], RemoteSystem.allCases)
    func everyLayoutTypesACommandLine(layout: String, system: RemoteSystem) {
        let table = TypingTable.table(layout: layout, system: system)
        #expect(table.layout == layout)
        let text = "sudo ls -la /usr/local/bin | grep \"a.b\" && echo $HOME > x; # 100%"
        #expect(table.strokes(for: text).missing.isEmpty)
    }

    @Test func phonePunctuationBecomesPlain() {
        // An American PC has no curly quotes; a Mac types them, so it does.
        let pc = TypingTable.table(layout: "en-US", system: .pc)
        let (strokes, missing) = pc.strokes(for: "“it’s”…")
        #expect(missing.isEmpty)
        #expect(strokes == pc.strokes(for: "\"it's\"...").strokes)
        #expect(american.strokes(for: Character("“")) == [Stroke(0x2F, .option)])
    }

    @Test func whatCantBeTypedIsNamedOnce() {
        let (strokes, missing) = american.strokes(for: "a😀b😀")
        #expect(missing == ["😀"])
        #expect(strokes.count == 2)
    }

    @Test func countsWhatTheComputerGets() {
        let pc = TypingTable.table(layout: "en-US", system: .pc)
        #expect(pc.typedLength(of: "a") == 1)
        #expect(pc.typedLength(of: "😀") == 0)
        #expect(pc.typedLength(of: "…") == 3)
        #expect(german.typedLength(of: "é") == 1)
        #expect(german.typedLength(of: "\n") == 1)
    }

    @Test func legends() {
        #expect(german.legend(0x1C) == "z")
        #expect(american.legend(0x1C) == "y")
        #expect(german.legend(0x24, .shift) == "/")
        #expect(german.legend(0x2E) == "´") // a dead key shows its accent
        #expect(german.legend(0x0F, .option) == "@")
    }

    @Test func unknownLayoutIsAmerican() {
        #expect(TypingTable.table(layout: "xx-XX", system: .mac).layout == "en-US")
        #expect(TypingTable.table(layout: nil, system: .pc).layout == "en-US")
    }

    @Test func edits() {
        #expect(TextEdit(from: "helo", to: "hello") == TextEdit(deletions: 1, insertion: "lo"))
        #expect(TextEdit(from: "abc", to: "ab") == TextEdit(deletions: 1, insertion: ""))
        #expect(TextEdit(from: "teh ", to: "the ") == TextEdit(deletions: 3, insertion: "he "))
        #expect(TextEdit(from: "a👨‍👩‍👧", to: "a") == TextEdit(deletions: 1, insertion: ""))
        #expect(TextEdit(from: "x", to: "x").isEmpty)
    }

    @Test func modifierUsages() {
        #expect(Modifiers([.command, .shift]).usages == [0xE1, 0xE3])
        #expect(Modifiers.rightOption.usages == [0xE6])
        #expect(HID.function(12) == 0x45)
        #expect(HID.function(13) == 0x68)
    }
}
