import RemoteControlKit
import SwiftUI

/// What iOS's keyboard lacks, above it: Escape, Tab, the modifiers and the
/// arrows, always there, and the rest one swipe away. With the compose line
/// open, text is written here first and typed at once.
struct KeyRow: View {
    let session: RemoteSession
    let width: CGFloat
    @Binding var composing: Bool
    let hide: () -> Void

    static let line: CGFloat = 42
    /// With the compose line open one row is enough, and the picture stays as
    /// large as it was.
    static func height(width: CGFloat, composing: Bool, isLow: Bool) -> CGFloat {
        if composing, isLow { return 0 }
        return width < 600 && !composing ? line * 2 + 18 : line + 12
    }

    private var isNarrow: Bool { width < 600 }

    var body: some View {
        VStack(spacing: 6) {
            if isNarrow, composing {
                HStack(spacing: 6) {
                    main
                    tools
                }
                .frame(height: Self.line)
            } else if isNarrow {
                main.frame(height: Self.line)
                HStack(spacing: 6) {
                    more
                    tools
                }
                .frame(height: Self.line)
            } else {
                HStack(spacing: 6) {
                    main.frame(width: min(width * 0.52, 480))
                    more
                    tools
                }
                .frame(height: Self.line)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var main: some View {
        var caps: [ComputerKeys.Cap] = [.named(HID.escape, "esc"), .symbol(HID.tab, "arrow.right.to.line", "Tab")]
        // A draft is typed at once: there's no key to hold these with.
        if !(isNarrow && composing) {
            caps += session.system == .mac ? [.modifier(.control), .modifier(.option), .modifier(.command)]
                : [.modifier(.control), .modifier(.command), .modifier(.option)]
        }
        if !isNarrow { caps.append(.modifier(.shift)) }
        caps += [.symbol(HID.left, "arrow.left", "Left"), .symbol(HID.down, "arrow.down", "Down"),
                 .symbol(HID.up, "arrow.up", "Up"), .symbol(HID.right, "arrow.right", "Right")]
        return Keys.row(session.keyboard, caps)
    }

    /// Keys used now and then, a page of them at a time, and the way to the
    /// next one.
    private var more: some View {
        HStack(spacing: 5) {
            GeometryReader { proxy in
                let gap: CGFloat = 5, count = max(Int((proxy.size.width + gap) / (42 + gap)), 1)
                let pages = stride(from: 0, to: Self.extras.count, by: count).map { Array(Self.extras[$0..<min($0 + count, Self.extras.count)]) }
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(pages.indices, id: \.self) { i in
                            HStack(spacing: gap) {
                                ForEach(pages[i], id: \.usage) { extra($0) }
                                // The last page's keys are no wider.
                                ForEach(pages[i].count..<count, id: \.self) { _ in Color.clear }
                            }
                            .frame(width: proxy.size.width)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .onChange(of: pages.count, initial: true) { _, n in pageCount = n }
            }
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 1)) { page = isLastPage ? 0 : (page ?? 0) + 1 }
            } label: {
                // As on a laptop: the key that gives the row its other keys.
                Text("fn")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle((page ?? 0) > 0 ? .black : .white)
                    .frame(width: 40)
                    .frame(maxHeight: .infinity)
                    .background((page ?? 0) > 0 ? .white : .white.opacity(0.1), in: .rect(cornerRadius: 8, style: .continuous))
                    .contentShape(.rect)
            }
            .buttonStyle(PressedStyle())
            .accessibilityLabel(isLastPage ? "First Keys" : "More Keys")
        }
    }

    @State private var page: Int? = 0
    @State private var pageCount = 1
    private var isLastPage: Bool { (page ?? 0) >= pageCount - 1 }

    private func extra(_ key: (usage: UInt8, label: String, spoken: String)) -> some View {
        Button { session.keyboard.tap(key.usage) } label: {
            Text(key.label)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.white.opacity(0.1), in: .rect(cornerRadius: 8, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(PressedStyle())
        .accessibilityLabel(key.spoken)
    }

    private static let extras: [(usage: UInt8, label: String, spoken: String)] =
        [(HID.delete, "del", "Forward Delete"), (HID.home, "home", "Home"), (HID.end, "end", "End"),
         (HID.pageUp, "pgup", "Page Up"), (HID.pageDown, "pgdn", "Page Down")]
        + (1...12).map { (HID.function($0), "F\($0)", "F\($0)") } + [(HID.insert, "ins", "Insert")]

    private var tools: some View { KeyRowTools(composing: $composing, hide: hide) }
}

struct KeyRowTools: View {
    @Binding var composing: Bool
    let hide: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            ToolButton(symbol: "square.and.pencil", label: composing ? "Type Directly" : "Write First, Then Send", isOn: composing) {
                composing.toggle()
            }
            ToolButton(symbol: "keyboard.chevron.compact.down", label: "Hide Keyboard", action: hide)
        }
        .frame(width: 46 * 2 + 5)
    }
}

/// A line to write in with autocorrection, any language and dictation. It
/// reaches the computer once it's sent, so nothing has to be corrected over
/// a connection with a delay.
struct ComposeLine: View {
    let session: RemoteSession
    /// Beside the buttons, where there's no height for a row of keys.
    var tools: KeyRowTools?
    @Binding var text: String
    @FocusState.Binding var focused: Bool
    /// A draft with characters the computer's keyboard doesn't have. The
    /// question about it takes the focus, which mustn't close the line.
    @Binding var incomplete: Incomplete?

    struct Incomplete {
        var missing: String
        var andReturn: Bool
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            TextField("Write to \(session.device.name)", text: $text, axis: .vertical)
                .lineLimit(1...4)
                .focused($focused)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.white.opacity(0.12), in: .rect(cornerRadius: 20, style: .continuous))
            Button { send(andReturn: false) } label: {
                Text("Type").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 42)
                    .background(.white.opacity(0.14), in: .capsule)
            }
            .buttonStyle(PressedStyle())
            .accessibilityLabel("Type It Without Return")
            Button { send(andReturn: true) } label: {
                HStack(spacing: 5) {
                    Text("Type")
                    Image(systemName: "return")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 13)
                .frame(minHeight: 42)
                .background(.white, in: .capsule)
            }
            .buttonStyle(PressedStyle())
            .accessibilityLabel("Type It and Press Return")
            if let tools { tools.frame(height: KeyRow.line) }
        }
        .disabled(!session.isConnected)
        .alert("Some characters can't be typed", isPresented: Binding(get: { incomplete != nil }, set: { if !$0 { incomplete = nil } }), presenting: incomplete) { i in
            Button("Type Without Them") { finish(andReturn: i.andReturn) }
            Button("Keep Editing", role: .cancel) {}
        } message: { i in
            Text("\(session.device.name)'s keyboard layout has no keys for \(i.missing)")
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .tint(.white)
    }

    private func send(andReturn: Bool) {
        let missing = session.keyboard.missing(in: text)
        guard missing.isEmpty else {
            incomplete = Incomplete(missing: missing.prefix(8).map(String.init).joined(separator: " "), andReturn: andReturn)
            return
        }
        finish(andReturn: andReturn)
    }

    /// The draft goes only once it's on its way.
    private func finish(andReturn: Bool) {
        guard session.keyboard.type(text) else { return }
        if andReturn { session.keyboard.tap(HID.returnKey) }
        text = ""
    }
}

struct ToolButton: View {
    let symbol: String
    let label: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isOn ? .black : .white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isOn ? .white : .white.opacity(0.1), in: .rect(cornerRadius: 8, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(PressedStyle())
        .accessibilityLabel(label)
    }
}

/// Reacts the moment it's touched.
struct PressedStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(configuration.isPressed ? nil : .easeOut(duration: 0.18), value: configuration.isPressed)
    }
}
