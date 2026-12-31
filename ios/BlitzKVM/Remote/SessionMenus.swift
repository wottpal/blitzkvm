import RemoteControlKit
import SwiftUI

/// Key combinations with a name, as the remote's system has them.
struct Shortcut: Identifiable {
    let name: String
    let symbol: String
    let held: Modifiers
    let key: Key
    var id: String { name }

    enum Key {
        case usage(UInt8)
        /// A letter: on which key it is depends on the remote's layout.
        case letter(Character)
    }

    static func groups(_ system: RemoteSystem) -> [[Shortcut]] {
        system == .mac ? [
            [.init(name: "Spotlight", symbol: "magnifyingglass", held: .command, key: .usage(HID.space)),
             .init(name: "Previous App", symbol: "arrow.left.arrow.right", held: .command, key: .usage(HID.tab)),
             .init(name: "Mission Control", symbol: "rectangle.3.group", held: .control, key: .usage(HID.up))],
            [.init(name: "Copy", symbol: "doc.on.doc", held: .command, key: .letter("c")),
             .init(name: "Paste", symbol: "doc.on.clipboard", held: .command, key: .letter("v")),
             .init(name: "Undo", symbol: "arrow.uturn.backward", held: .command, key: .letter("z")),
             .init(name: "Select All", symbol: "selection.pin.in.out", held: .command, key: .letter("a"))],
            [.init(name: "Close Window", symbol: "xmark.square", held: .command, key: .letter("w")),
             .init(name: "Quit App", symbol: "power", held: .command, key: .letter("q")),
             .init(name: "Force Quit", symbol: "exclamationmark.octagon", held: [.option, .command], key: .usage(HID.escape)),
             .init(name: "Lock Screen", symbol: "lock", held: [.control, .command], key: .letter("q"))],
        ] : [
            [.init(name: "Start", symbol: "square.grid.2x2", held: .control, key: .usage(HID.escape)),
             .init(name: "Previous App", symbol: "arrow.left.arrow.right", held: .option, key: .usage(HID.tab)),
             .init(name: "Task View", symbol: "rectangle.3.group", held: .command, key: .usage(HID.tab))],
            [.init(name: "Copy", symbol: "doc.on.doc", held: .control, key: .letter("c")),
             .init(name: "Paste", symbol: "doc.on.clipboard", held: .control, key: .letter("v")),
             .init(name: "Undo", symbol: "arrow.uturn.backward", held: .control, key: .letter("z")),
             .init(name: "Select All", symbol: "selection.pin.in.out", held: .control, key: .letter("a"))],
            [.init(name: "Close Window", symbol: "xmark.square", held: .option, key: .usage(HID.function(4))),
             .init(name: "Ctrl-Alt-Delete", symbol: "exclamationmark.octagon", held: [.control, .option], key: .usage(HID.delete)),
             .init(name: "Task Manager", symbol: "chart.bar", held: [.control, .shift], key: .usage(HID.escape)),
             .init(name: "Lock Screen", symbol: "lock", held: .command, key: .letter("l"))],
        ]
    }

    @MainActor func press(on keyboard: RemoteKeyboard) {
        switch key {
        case .usage(let usage): keyboard.chord(held, usage)
        case .letter(let c):
            if let stroke = keyboard.table.strokes(for: c)?.first { keyboard.chord(held, stroke.usage) }
        }
    }
}

struct ShortcutsMenu<Label: View>: View {
    let session: RemoteSession
    @ViewBuilder let label: Label

    var body: some View {
        Menu {
            ForEach(Array(Shortcut.groups(session.system).enumerated()), id: \.offset) { _, group in
                Section {
                    ForEach(group) { s in
                        Button(s.name, systemImage: s.symbol) { s.press(on: session.keyboard) }
                    }
                }
            }
        } label: { label }
        .menuOrder(.fixed)
        .accessibilityLabel("Shortcuts")
        .disabled(!session.isConnected)
    }
}

struct MoreMenu<Label: View>: View {
    let session: RemoteSession
    @Binding var touchMode: PointerMode
    @Binding var askPower: RemoteSession.Power?
    @State private var sound = RemoteSession.playsSound
    @ViewBuilder let label: Label

    var body: some View {
        Menu {
            Section {
                Button("Type Clipboard", systemImage: "doc.on.clipboard") {
                    if let text = UIPasteboard.general.string, !text.isEmpty { session.keyboard.type(text) } else { session.show("There's no text on the clipboard") }
                }
                Button("Wake", systemImage: "sun.max") { session.wake() }
                if session.hasPowerControl {
                    Menu("Power", systemImage: "power") {
                        Button("Press Power Button") { askPower = .press }
                        Button("Hold Power Button", role: .destructive) { askPower = .hold }
                        Button("Press Reset", role: .destructive) { askPower = .reset }
                    }
                }
            }
            Section {
                Menu("Display Size", systemImage: "textformat.size") {
                    Section("Fits \(session.device.name)'s display to this screen") {
                        Button("Larger Text") { session.fitDisplay(.larger) }
                        Button("Balanced") { session.fitDisplay(.balanced) }
                        Button("More Space") { session.fitDisplay(.more) }
                    }
                    if session.isFitted {
                        Button("Original Size", systemImage: "arrow.uturn.backward") { session.restoreDisplay() }
                    }
                }
                Picker(selection: Binding(get: { session.keyboard.table.layout }, set: { session.setLayout($0) })) {
                    ForEach(TypingTable.layouts(system: session.system), id: \.layout) { Text($0.name).tag($0.layout) }
                } label: { SwiftUI.Label("Keyboard Layout", systemImage: "keyboard") }
                .pickerStyle(.menu)
                Picker(selection: $touchMode) {
                    Text("Trackpad").tag(PointerMode.trackpad)
                    Text("Direct Touch").tag(PointerMode.direct)
                } label: { SwiftUI.Label("Touch in Full Screen", systemImage: "hand.point.up.left") }
                .pickerStyle(.menu)
                Picker(selection: quality) {
                    Text("Automatic").tag(String?.none)
                    ForEach(["maximum", "high", "balanced", "low", "minimal"], id: \.self) { Text($0.capitalized).tag(String?.some($0)) }
                } label: { SwiftUI.Label("Picture Quality", systemImage: "dial.medium") }
                .pickerStyle(.menu)
            }
            Section {
                Toggle("Sound", systemImage: "speaker.wave.2", isOn: Binding(get: { sound }, set: { sound = $0; session.setSound($0) }))
                Toggle("BIOS Pointer", systemImage: "gamecontroller",
                       isOn: Binding(get: { session.relativePointer }, set: {
                           session.relativePointer = $0
                           session.show($0 ? "The picture works as a trackpad now" : "The pointer goes where you point again", for: 4)
                       }))
            }
        } label: { label }
        .menuOrder(.fixed)
        .accessibilityLabel("More")
        .disabled(!session.isConnected)
    }

    private var quality: Binding<String?> {
        Binding(get: { session.device.adaptiveQuality ? nil : session.device.qualityLevel }, set: { session.setQuality($0) })
    }
}
