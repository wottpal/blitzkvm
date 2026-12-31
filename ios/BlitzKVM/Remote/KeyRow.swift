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
    static func height(width: CGFloat) -> CGFloat { width < 600 ? line * 2 + 18 : line + 12 }

    private var isNarrow: Bool { width < 600 }

    var body: some View {
        VStack(spacing: 6) {
            if isNarrow {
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
        caps += session.system == .mac ? [.modifier(.control), .modifier(.option), .modifier(.command)]
            : [.modifier(.control), .modifier(.command), .modifier(.option)]
        if !isNarrow { caps.append(.modifier(.shift)) }
        caps += [.symbol(HID.left, "arrow.left", "Left"), .symbol(HID.down, "arrow.down", "Down"),
                 .symbol(HID.up, "arrow.up", "Up"), .symbol(HID.right, "arrow.right", "Right")]
        return Keys.row(session.keyboard, caps)
    }

    /// Keys used now and then, which scroll: as many whole ones as fit, and
    /// the edge of the next.
    private var more: some View {
        GeometryReader { proxy in
            let gap: CGFloat = 5, count = max(((proxy.size.width - Self.peek) / (46 + gap)).rounded(.down), 1)
            extras(keyWidth: (proxy.size.width - Self.peek) / count - gap, gap: gap)
        }
    }

    /// What shows of the next key, fading out.
    private static let peek: CGFloat = 14

    private func extras(keyWidth: CGFloat, gap: CGFloat) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: gap) {
                ForEach(Self.extras, id: \.usage) { key in
                    Button { session.keyboard.tap(key.usage) } label: {
                        Text(key.label)
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: keyWidth)
                            .frame(maxHeight: .infinity)
                            .background(.white.opacity(0.1), in: .rect(cornerRadius: 8, style: .continuous))
                            .contentShape(.rect)
                    }
                    .buttonStyle(PressedStyle())
                    .accessibilityLabel(key.spoken)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.trailing, Self.peek, for: .scrollContent)
        .scrollIndicators(.hidden)
        .mask {
            // Fades out where more keys follow.
            HStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Self.peek)
            }
        }
    }

    private static let extras: [(usage: UInt8, label: String, spoken: String)] =
        [(HID.delete, "del", "Forward Delete"), (HID.home, "home", "Home"), (HID.end, "end", "End"),
         (HID.pageUp, "pg up", "Page Up"), (HID.pageDown, "pg dn", "Page Down")]
        + (1...12).map { (HID.function($0), "F\($0)", "F\($0)") } + [(HID.insert, "ins", "Insert")]

    private var tools: some View {
        HStack(spacing: 5) {
            ToolButton(symbol: "text.bubble", label: composing ? "Type Directly" : "Write First, Then Send", isOn: composing) {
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
    @Binding var text: String
    @FocusState.Binding var focused: Bool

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
        }
        .disabled(!session.isConnected)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .tint(.white)
    }

    private func send(andReturn: Bool) {
        session.keyboard.type(text)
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
