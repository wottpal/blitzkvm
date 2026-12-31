import CoreGraphics
import Testing
@testable import RemoteControlKit

private let phone = CGSize(width: 402, height: 874), phoneSafe = SessionLayout.Insets(top: 62, bottom: 34)
private let duoOpen = CGSize(width: 669, height: 951), duoSafe = SessionLayout.Insets(top: 40, bottom: 20)
private let fold = CGRect(x: 0, y: 455, width: 669, height: 40)

@Suite struct SessionLayoutTests {
    /// Every part that takes touches.
    func parts(_ l: SessionLayout) -> [CGRect] {
        var out = [l.trackpad, l.keys, l.leftClick, l.rightClick].compactMap { $0 }
        switch l.controls {
        case .row(let r): out.append(r)
        case .column(let r): out.append(r)
        case .none: break
        }
        return out
    }

    @Test(arguments: [
        SessionLayout.Input(size: phone, safe: phoneSafe),
        .init(size: phone, safe: phoneSafe, keyboard: .system(height: 380)),
        .init(size: CGSize(width: 874, height: 402), safe: .init(leading: 62, bottom: 20, trailing: 62)),
        .init(size: CGSize(width: 874, height: 402), safe: .init(leading: 62, bottom: 20, trailing: 62), keyboard: .computer),
        .init(size: CGSize(width: 320, height: 568), safe: .init(top: 20)),
        .init(size: duoOpen, safe: duoSafe),
        .init(size: duoOpen, safe: duoSafe, keyboard: .computer),
        .init(size: CGSize(width: 951, height: 669), safe: .init(top: 20, bottom: 20, trailing: 50), keyboard: .computer),
        .init(size: CGSize(width: 951, height: 669), safe: .init(top: 20, bottom: 20, trailing: 50)),
        .init(size: duoOpen, safe: duoSafe, fold: fold),
        .init(size: duoOpen, safe: duoSafe, fold: fold, keyboard: .computer),
        .init(size: duoOpen, safe: duoSafe, fold: fold, keyboard: .system(height: 360)),
    ])
    func everythingIsOnScreenAndApart(_ input: SessionLayout.Input) {
        let l = SessionLayout(input), screen = CGRect(origin: .zero, size: input.size)
        #expect(screen.contains(l.stage) && l.stage.height >= 40)
        let parts = parts(l)
        for (i, a) in parts.enumerated() {
            #expect(a.width >= 44 && a.height >= 44, "\(a)")
            #expect(screen.contains(a), "\(a)")
            #expect(a.maxY <= input.size.height - input.safe.bottom + 0.5, "\(a)")
            for b in parts.dropFirst(i + 1) { #expect(!a.insetBy(dx: 0.5, dy: 0.5).intersects(b), "\(a) \(b)") }
            if let fold = input.fold { #expect(!a.intersects(fold), "\(a) lies in the fold") }
        }
    }

    @Test func foldedItIsALaptop() throws {
        let l = SessionLayout(.init(size: duoOpen, safe: duoSafe, fold: fold))
        #expect(l.isLaptop)
        #expect(l.stage.maxY == fold.minY)
        let keys = try #require(l.keys), pad = try #require(l.trackpad)
        #expect(keys.minY > fold.maxY && pad.minY > keys.maxY)
        #expect(pad.width > 380 && pad.height > 100, "\(pad)")
        // Keys as wide as on a laptop, or nearly.
        #expect(keys.width / 15 > 40)
        #expect(keys.height / 5.85 > 36, "\(keys)")
    }

    @Test func aFoldFromTopToBottomChangesNothing() {
        let open = CGSize(width: 951, height: 669)
        let l = SessionLayout(.init(size: open, fold: CGRect(x: 455, y: 0, width: 40, height: 669)))
        #expect(!l.isLaptop)
        #expect(l == SessionLayout(.init(size: open)))
    }

    @Test func uprightThePictureIsWholeAndTheTrackpadNearTheThumb() throws {
        let l = SessionLayout(.init(size: phone, safe: phoneSafe))
        #expect(l.stage.height >= 402 / (16.0 / 9))
        let pad = try #require(l.trackpad)
        #expect(pad.midY > phone.height * 0.6)
        #expect(pad.height > 230, "\(pad)")
    }

    @Test func sidewaysTheControlsSitBesideThePicture() {
        let l = SessionLayout(.init(size: CGSize(width: 874, height: 402), safe: .init(leading: 62, bottom: 20, trailing: 62)))
        #expect(l.stage == CGRect(x: 0, y: 0, width: 874, height: 402))
        guard case .column(let bar) = l.controls else { Issue.record("\(l.controls)"); return }
        let picture = (874 + 402 * 16 / 9.0) / 2
        #expect(bar.minX >= picture)
        // Nearly square: below it.
        let open = SessionLayout(.init(size: CGSize(width: 951, height: 669)))
        guard case .row(let row) = open.controls else { Issue.record("\(open.controls)"); return }
        #expect(row.minY >= open.stage.maxY)
        #expect(open.stage.height >= 951 / (16 / 9.0))
        // Closed, on its side: the picture gives way a little.
        let closed = SessionLayout(.init(size: CGSize(width: 678, height: 466), safe: .init(bottom: 21)))
        guard case .row(let below) = closed.controls else { Issue.record("\(closed.controls)"); return }
        #expect(below.minY >= closed.stage.maxY && closed.stage.height > 340)
    }
}

@Suite struct ComputerKeysTests {
    /// @ on a German PC is AltGr+Q: with the left Alt it's a shortcut.
    @Test func aPCsRightAltIsAltGr() throws {
        let at = try #require(TypingTable.table(layout: "de-DE", system: .pc).strokes(for: "@")?.first)
        let keys = ComputerKeys(layout: "de-DE", system: .pc).rows.last!.keys.map(\.usage)
        #expect(at.modifiers.usages.allSatisfy(keys.contains))
    }

    @Test(arguments: ["de-DE", "en-US", "fr-FR", "en-UK"], RemoteSystem.allCases)
    func rowsAreFullAndKeysApart(layout: String, system: RemoteSystem) {
        let keys = ComputerKeys(layout: layout, system: system)
        let frames = keys.frames(in: CGSize(width: 653, height: 248), gap: 5)
        for (i, a) in frames.enumerated() {
            #expect(a.frame.minX >= -0.01 && a.frame.maxX <= 653.01 && a.frame.maxY <= 248.01)
            for b in frames.dropFirst(i + 1) { #expect(!a.frame.insetBy(dx: 0.01, dy: 0.01).intersects(b.frame), "\(a.key.id) \(b.key.id)") }
        }
        #expect(abs(frames.map(\.frame.maxX).max()! - 653) < 0.01)
        // Each usage once, but for the modifiers on both sides.
        let usages = keys.rows.flatMap(\.keys).filter { if case .modifier = $0.cap { false } else { true } }.map(\.usage)
        #expect(Set(usages).count == usages.count)
    }

    @Test(arguments: RemoteSystem.allCases)
    func aGermanKeyboardLooksGerman(system: RemoteSystem) {
        let table = TypingTable.table(layout: "de-DE", system: system)
        let labels = ComputerKeys(layout: "de-DE", system: system).rows.map { row in
            String(row.keys.compactMap { key -> Character? in
                guard case .character(let u) = key.cap else { return nil }
                return table.legend(u)
            })
        }
        #expect(labels[1] == "^1234567890ß´")
        #expect(labels[2] == "qwertzuiopü+#")
        #expect(labels[3] == "asdfghjklöä")
        #expect(labels[4] == "<yxcvbnm,.-")
    }

    @Test func anAmericanOneAmerican() {
        let table = TypingTable.table(layout: "en-US", system: .mac)
        let row = ComputerKeys(layout: "en-US", system: .mac).rows[4]
        #expect(row.keys.count == 12)
        #expect(table.legend(0x35) == "`" && table.legend(0x31) == "\\")
    }
}
