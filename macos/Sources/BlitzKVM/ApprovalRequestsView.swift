import AppKit
import ApprovalKit
import JetKVMCore
import SwiftUI

/// The approval panel's requests, one question at a time. The panel asks one
/// request as the question its approval answers ("Run this with sudo on Mac
/// mini?"), with the proof under it and the answers in one box. The other
/// requests wait as rows without answer buttons, so the panel never holds
/// two Approve buttons.
struct ApprovalRequestsView: View {
    let content: ApprovalPanelContent
    @State private var settling = false
    /// The request the user opened. Without one, the oldest that waits for
    /// an answer is the question.
    @State private var chosen: String?

    /// Three at most, oldest first: a new request goes below (or waits).
    private static let shown = 3

    var body: some View {
        let open = Array(content.open.prefix(Self.shown))
        let ended = Array(content.ended.prefix(Self.shown))
        let question = Self.question(open, chosen: chosen)
        VStack(spacing: 0) {
            ForEach(open) { r in
                RequestView(content: content, request: r, isQuestion: r.id == question, settling: settling) { chosen = r.id }
                    .overlay(alignment: .top) { if r.id != open.first?.id { Divider() } }
            }
            if content.open.count > Self.shown {
                Text("\(content.open.count - Self.shown) more waiting. They show once these are answered.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, C.inset)
                    .padding(.vertical, 10)
                    .overlay(alignment: .top) { Divider() }
            }
            ForEach(ended) { r in
                EndedRow(ended: r)
                    .overlay(alignment: .top) { if !open.isEmpty || r.id != ended.first?.id { Divider() } }
            }
        }
        .padding(.top, 14) // below the close button
        .animation(.snappy(duration: 0.2), value: content.open.map(\.id) + content.ended.map(\.id) + [question ?? ""])
        // Opening another request moves the answer box too.
        .modifier(ClickSettle(key: content.settleKey(shown: Self.shown) + [question ?? ""], isSettling: $settling))
        .frame(width: C.width)
    }

    /// The request that is asked now: the one the user opened while it still
    /// waits for an answer, else the oldest that does.
    private static func question(_ open: [ApprovalPanelContent.Request], chosen: String?) -> String? {
        let waiting = open.filter(\.waitsForAnswer)
        return (waiting.first { $0.id == chosen } ?? waiting.first)?.id
    }
}

/// Sizes. Explicit widths keep the panel's sizing simple.
private enum C {
    static let width: CGFloat = 420
    static let inset: CGFloat = 16
    static let inner = width - 2 * inset
    /// Lines of a command that show before "Show All".
    static let lines = 8
}

private extension ApprovalPanelContent.Request {
    var waitsForAnswer: Bool { state == "pending" && answered == nil }
}

// MARK: One request

/// A request: the question with its answers, or a row while another request
/// is the question. One view for both, so a typed password stays when the
/// user looks at another request.
private struct RequestView: View {
    let content: ApprovalPanelContent
    let request: ApprovalPanelContent.Request
    let isQuestion: Bool
    let settling: Bool
    let open: () -> Void
    @State private var typed = ""
    @State private var remember = true
    @State private var busy = false
    @State private var error: String?
    @State private var showsDetails = false
    @State private var showsAll = false
    @State private var hovers = false

    private var s: ApprovalSummary { request.summary }
    private var typing: Bool { Kind.isTyping(s.kind) }

    var body: some View {
        if isQuestion {
            questionCard
        } else if request.waitsForAnswer {
            Button(action: open) {
                Row(symbol: s.symbol, title: s.title, subtitle: "\(s.kindName) on \(s.targetName) · code \(s.code)") {
                    TimeLeftLabel(expires: s.expires)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .background(Color.primary.opacity(hovers ? 0.05 : 0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovers = $0 }
            .help("Show this request and its answers.")
            .accessibilityHint("Shows this request and its answers.")
        } else if let answer = request.answered {
            Row(symbol: s.symbol, title: s.title, subtitle: "\(answer). Waiting for the JetKVM…", status: "hourglass") {}
        } else {
            Row(symbol: s.symbol, title: s.title,
                subtitle: "Approved on \(request.approvedBy ?? "an approver"). The JetKVM answers the prompt…", status: "keyboard") {}
        }
    }

    // MARK: The question

    private var questionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    KindBadge(symbol: s.symbol, side: 20)
                    Text("\(s.kindName) · via \(s.brokerName)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Image(systemName: "timer")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    TimeLeftLabel(expires: s.expires)
                }
                Text(Self.question(s))
                    .font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            if let by = s.requestedBy { askedFor(by) }
            if typing { prompt } else { subject }
            if !s.chain.isEmpty || (!typing && !s.evidence.isEmpty) { details }
            answers
        }
        .padding(C.inset)
    }

    /// What approving does, as a question the buttons answer.
    private static func question(_ s: ApprovalSummary) -> String {
        switch s.kind {
        case Kind.sudo: "Run this with sudo on \(s.targetName)?"
        case Kind.confirm: "Confirm this on \(s.targetName)?"
        case Kind.onePassword: "Authorize 1Password on \(s.targetName)?"
        case Kind.securityAgent:
            s.password.map { "Type your \($0.name) on \(s.targetName)?" } ?? "Answer the password dialog on \(s.targetName)?"
        case Kind.unlock: "Unlock \(s.targetName)?"
        default: "Approve this on \(s.targetName)?"
        }
    }

    @ViewBuilder
    private func askedFor(_ by: String) -> some View {
        if s.requestedElsewhere {
            Label("Asked for on \(by), not on this Mac.", systemImage: "exclamationmark.triangle.fill")
                .labelStyle(WarningLabel())
                .font(.callout.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            Label("Asked for on this Mac.", systemImage: "person.crop.circle.badge.checkmark")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// sudo and confirm: the command or the script's text, whole, and who
    /// runs it through which processes.
    @ViewBuilder
    private var subject: some View {
        let command = s.kind != Kind.confirm
        let detail = Self.detail(s)
        VStack(alignment: .leading, spacing: 8) {
            if command {
                SubjectText(text: s.title, mono: true, showsAll: $showsAll)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                if let detail { detailText(detail) }
            } else {
                // The script's own words, set apart as a quote.
                VStack(alignment: .leading, spacing: 4) {
                    SubjectText(text: s.title, mono: false, showsAll: $showsAll)
                    if let detail { detailText(detail) }
                }
                .padding(.leading, 11)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.accentColor.opacity(0.7)).frame(width: 3)
                }
            }
        }
        if s.requester != nil || !s.chain.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(s.chain.isEmpty ? "Requested by \(s.requester ?? "")"
                        : s.requester.map { "Requested by \($0) through" } ?? "Requested through")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if !s.chain.isEmpty { Trail(chain: s.chain) }
            }
        }
    }

    /// 1Password, password dialogs and the lock screen: the JetKVM acts on
    /// the screen, so the screen is what to judge.
    @ViewBuilder
    private var prompt: some View {
        if let shot = request.screen, let image = ScreenImages.image(request) {
            // One height with and without the prompt's window, so the
            // answers are at the same place for every request of a kind.
            let window = PromptWindow.rect(s, in: image.size)
            ScreenPicture(image: image, taken: shot.taken, target: s.targetName, prompt: window,
                          promptFact: window == nil ? nil : s.evidence.first { $0.label == ApprovalSummary.dialogFact }?.value,
                          size: CGSize(width: C.inner, height: 200), caption: true)
        }
        if s.title + "?" != Self.question(s) || s.detail != nil || !shownFacts.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                if s.title + "?" != Self.question(s) {
                    Text(s.title)
                        .font(.callout.weight(.medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail = s.detail { detailText(detail) }
                if !shownFacts.isEmpty { facts.padding(.top, 3) }
            }
        }
    }

    /// The evidence as text. The window of a prompt is left out where the
    /// picture marks it: its numbers are under the large picture.
    private var shownFacts: [ApprovalSummary.Fact] {
        guard typing, let size = ScreenImages.image(request)?.size,
              PromptWindow.rect(s, in: size) != nil else { return s.evidence }
        return s.evidence.filter { $0.label != ApprovalSummary.dialogFact }
    }

    /// What the remote computer measured about its screen.
    private var facts: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
            ForEach(shownFacts) { fact in
                GridRow {
                    Text(fact.label).foregroundStyle(.secondary)
                    Text(fact.value).textSelection(.enabled)
                }
            }
        }
        .font(.caption)
    }

    private func detailText(_ detail: String) -> some View {
        Text(detail)
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The detail without the line that names the processes: the trail
    /// shows them, with their signatures.
    private static func detail(_ s: ApprovalSummary) -> String? {
        guard let detail = s.detail, !s.chain.isEmpty else { return s.detail }
        let names = s.chain.map(\.name)
        let repeats = ["Run by " + names.joined(separator: " ← "), "Run by " + names.dropFirst().joined(separator: " ← ")]
        let rest = detail.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !repeats.contains(String($0)) }
            .joined(separator: "\n")
        return rest.isEmpty ? nil : rest
    }

    private var details: some View {
        DisclosureGroup(isExpanded: $showsDetails) {
            VStack(alignment: .leading, spacing: 8) {
                // Outermost first, as the trail.
                ForEach(s.chain.reversed()) { ProcessLineView(line: $0) }
                if !typing, !s.evidence.isEmpty { facts }
            }
            .padding(.top, 6)
        } label: {
            Text(s.chain.isEmpty ? "What \(s.targetName) reports" : "Signatures, paths and arguments")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: The answers

    /// Part of the command is hidden: it can't be approved unread.
    private var hidesText: Bool {
        !typing && !showsAll && SubjectText.lines(s.title, mono: s.kind != Kind.confirm) > C.lines
    }

    private var answers: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text(s.code)
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .accessibilityLabel("Code \(s.code.map(String.init).joined(separator: " "))")
                Text(s.codeHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                // sudo and confirm show the code on the remote screen: the
                // picture is where to check it.
                if !typing, let shot = request.screen, let image = ScreenImages.image(request) {
                    ScreenPicture(image: image, taken: shot.taken, target: s.targetName, prompt: nil,
                                  size: CGSize(width: 92, height: min(92 * image.size.height / image.size.width, 62)), caption: false)
                }
            }
            if let password = s.password { passwordPart(password) }
            if hidesText {
                Label("Part of the \(s.kind == Kind.sudo ? "command" : "text") is hidden. Show all of it to approve.",
                      systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(WarningLabel())
                    .font(.callout)
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(role: .destructive) { deny() } label: { Text("Deny").frame(minWidth: 52) }
                Spacer()
                if s.canGrant {
                    Button("Allow for 10 min") { approve(grant: true) }
                        .disabled(hidesText)
                        .help("Approves this, and for 10 minutes the same user's requests of this kind from the same terminal without asking.")
                }
                Button { approve(grant: false) } label: {
                    Label("Approve", systemImage: "touchid").frame(minWidth: 72)
                }
                .buttonStyle(.borderedProminent)
                .disabled(hidesText || (s.password.map { !$0.stored && typed.isEmpty } ?? false))
            }
            .controlSize(.large)
            .disabled(busy || settling)
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func passwordPart(_ password: ApprovalSummary.Password) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(password.stored ? "The JetKVM types your \(password.name), stored on this Mac."
                    : "The JetKVM types your \(password.name) for this approval.",
                  systemImage: "key.fill")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if !password.stored {
                SecureField(password.name, text: $typed)
                    .textFieldStyle(.roundedBorder)
                Toggle("Remember for \(s.targetName)", isOn: $remember)
                    .font(.callout)
            }
        }
    }

    private func approve(grant: Bool) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await content.approve(request.id, grant, typed.isEmpty ? nil : typed, remember)
                typed = ""
            } catch where ApprovalService.isCancellation(error) {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func deny() {
        do {
            try content.deny(request.id)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: Rows

/// A request that is not the question: waiting, answered or ended.
private struct Row<Trailing: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    /// A symbol before the subtitle, for a state.
    var status: String?
    var statusStyle = AnyShapeStyle(.secondary)
    var dimmed = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            KindBadge(symbol: symbol, side: 28)
                .opacity(dimmed ? 0.6 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let status {
                        Image(systemName: status)
                            .foregroundStyle(statusStyle)
                            .accessibilityHidden(true)
                    }
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, C.inset)
        .padding(.vertical, 10)
    }
}

/// A request that ended a moment ago: how, and on which approver.
private struct EndedRow: View {
    let ended: ApprovalPanelContent.Ended

    var body: some View {
        let outcome = ended.outcome
        let text = [outcome.title, outcome.detail].compactMap { $0 }.joined(separator: " · ")
        Row(symbol: ended.summary.symbol, title: ended.summary.title, subtitle: text,
            status: outcome.failed ? "exclamationmark.triangle.fill" : nil, statusStyle: AnyShapeStyle(.orange), dimmed: true) {}
    }
}

// MARK: Parts

/// The kind's symbol on a tile.
private struct KindBadge: View {
    let symbol: String
    let side: CGFloat

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.47, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: side * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// An orange symbol before text that keeps its own color: orange text is
/// hard to read on a light panel.
private struct WarningLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.foregroundStyle(.orange)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The command (monospaced) or the script's text: whole up to `C.lines`
/// lines, and whole on request beyond.
private struct SubjectText: View {
    let text: String
    let mono: Bool
    @Binding var showsAll: Bool

    /// The text's width inside the command's box, or beside the quote's bar.
    private static func width(mono: Bool) -> CGFloat { C.inner - (mono ? 20 : 11) }
    private static func font(mono: Bool) -> NSFont {
        mono ? .monospacedSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 13, weight: .medium)
    }

    /// The lines the text takes, measured as AppKit wraps it (the view's
    /// own size must not be asked for: the panel sizes itself to it).
    static func lines(_ text: String, mono: Bool) -> Int {
        let font = font(mono: mono)
        let box = (text as NSString).boundingRect(with: NSSize(width: width(mono: mono), height: .greatestFiniteMagnitude),
                                                  options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return Int((box.height / NSLayoutManager().defaultLineHeight(for: font)).rounded(.up))
    }

    var body: some View {
        let lines = Self.lines(text, mono: mono)
        let long = lines > C.lines
        VStack(alignment: .leading, spacing: 6) {
            if long, showsAll, lines > 20 {
                // A very long command scrolls, so the panel stays on screen.
                ScrollView(.vertical) {
                    words.fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 300)
            } else {
                words
                    .lineLimit(long && !showsAll ? C.lines : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if long {
                Button(showsAll ? "Show Less" : "Show All \(lines) Lines") { showsAll.toggle() }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        }
    }

    private var words: some View {
        Text(text)
            .font(Font(Self.font(mono: mono)))
            .textSelection(.enabled)
    }
}

/// The processes a request came through, outermost first: "Terminal ›
/// node › zsh › sudo". Unsigned and ad hoc signed code is marked.
private struct Trail: View {
    /// As the summary has it: the asking process first.
    let chain: [ApprovalSummary.ProcessLine]

    var body: some View {
        let path = Array(chain.reversed())
        Flow(spacing: 5, lineSpacing: 5) {
            ForEach(path) { line in
                HStack(spacing: 5) {
                    if line.id != path.first?.id {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    chip(line)
                }
            }
        }
        .frame(width: C.inner, alignment: .leading)
    }

    private func chip(_ line: ApprovalSummary.ProcessLine) -> some View {
        let flagged = line.signer != nil && !line.trusted
        return HStack(spacing: 4) {
            if flagged {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            Text(flagged ? "\(line.name) · \(line.signer ?? "")" : line.name)
                .lineLimit(1)
        }
        .font(.callout.weight(flagged ? .semibold : .regular))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(flagged ? Color.orange.opacity(0.2) : Color.primary.opacity(0.07), in: Capsule())
        .overlay { if flagged { Capsule().strokeBorder(Color.orange.opacity(0.7)) } }
        .help([line.signer.map { "Signed by: \($0)" }, line.path, "pid \(String(line.pid))"].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([line.name, line.signer].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Items in rows that wrap at the width it gets.
private struct Flow: Layout {
    let spacing: CGFloat
    let lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = arrange(subviews, width: bounds.width)
        for (subview, frame) in zip(subviews, placed.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), frames)
    }
}

// MARK: The remote screen

/// The remote screen's pictures, decoded once: a card's body runs on every
/// key typed into its password field.
@MainActor
private enum ScreenImages {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(_ request: ApprovalPanelContent.Request) -> NSImage? {
        guard let screen = request.screen else { return nil }
        let key = "\(request.id)/\(screen.jpeg.count)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let image = NSImage(data: screen.jpeg), image.size.width > 0, image.size.height > 0 else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

/// The window of the prompt in the picture, where the remote computer
/// measured it and the picture shows the display it measured on.
private enum PromptWindow {
    static func rect(_ s: ApprovalSummary, in picture: CGSize) -> CGRect? {
        guard let window = s.promptWindow, let display = s.display, window.width >= 20, window.height >= 20,
              abs(picture.width / picture.height - display.width / display.height) < 0.03 else { return nil }
        let k = picture.width / display.width
        let rect = CGRect(x: window.minX * k, y: window.minY * k, width: window.width * k, height: window.height * k)
            .intersection(CGRect(origin: .zero, size: picture))
        return rect.isNull || rect.width < 20 || rect.height < 20 ? nil : rect
    }
}

/// The remote screen as the JetKVM saw it when the request came in, close
/// on the prompt's window when the remote computer measured it. A click
/// shows the whole screen larger.
private struct ScreenPicture: View {
    let image: NSImage
    let taken: Date
    let target: String
    /// In the picture's coordinates, from the top left.
    let prompt: CGRect?
    /// The evidence's words for that window, for the large picture.
    var promptFact: String?
    let size: CGSize
    let caption: Bool
    @State private var enlarged = false

    private var whole: String {
        "\(target) at \(taken.formatted(date: .omitted, time: .standard)), when the request came in."
    }

    var body: some View {
        let time = taken.formatted(date: .omitted, time: .standard)
        let shape = RoundedRectangle(cornerRadius: caption ? 8 : 6, style: .continuous)
        Button { enlarged = true } label: {
            ScreenCrop(image: image, focus: prompt, outline: prompt, size: size)
                .overlay(alignment: .bottomLeading) {
                    if caption {
                        Text(prompt == nil ? "\(target) at \(time)" : "The prompt on \(target) at \(time)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(6)
                    }
                }
                .overlay(alignment: caption ? .topTrailing : .bottomTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: caption ? 10 : 8, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(caption ? 5 : 3)
                        .background(.black.opacity(0.6), in: Circle())
                        .padding(caption ? 6 : 3)
                        .accessibilityHidden(true)
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.12)))
        }
        .buttonStyle(.plain)
        .help("\(whole) Click to enlarge.")
        .accessibilityLabel("Screen of \(target)")
        .accessibilityHint("Shows the picture larger.")
        .popover(isPresented: $enlarged, arrowEdge: .leading) {
            let width = min(max(image.size.width, 640), 960)
            VStack(alignment: .leading, spacing: 6) {
                ScreenCrop(image: image, focus: nil, outline: prompt,
                           size: CGSize(width: width, height: width * image.size.height / image.size.width))
                Text([whole, promptFact.map { "The outline is the prompt's window: \($0)." }].compactMap { $0 }.joined(separator: " "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(8)
        }
    }
}

/// The picture in a frame of `size`: the whole of it, or as close on
/// `focus` as its pixels allow, with `outline` marked.
private struct ScreenCrop: View {
    let image: NSImage
    let focus: CGRect?
    let outline: CGRect?
    let size: CGSize

    var body: some View {
        let full = image.size
        let fill = max(size.width / full.width, size.height / full.height)
        // The whole picture fits the frame (the lock screen's field is at
        // an edge); close on a window, the picture fills it.
        let scale = focus.map { max(fill, min(1, 0.84 * size.height / $0.height, 0.9 * size.width / $0.width)) }
            ?? min(size.width / full.width, size.height / full.height)
        let center = focus.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: full.width / 2, y: full.height / 2)
        let x = focus == nil ? (size.width - full.width * scale) / 2
            : min(0, max(size.width - full.width * scale, size.width / 2 - center.x * scale))
        let y = focus == nil ? (size.height - full.height * scale) / 2
            : min(0, max(size.height - full.height * scale, size.height / 2 - center.y * scale))
        ZStack(alignment: .topLeading) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: full.width * scale, height: full.height * scale)
            if let outline {
                RoundedRectangle(cornerRadius: 12 * scale + 3, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .frame(width: outline.width * scale + 8, height: outline.height * scale + 8)
                    .offset(x: outline.minX * scale - 4, y: outline.minY * scale - 4)
            }
        }
        .frame(width: full.width * scale, height: full.height * scale, alignment: .topLeading)
        .offset(x: x, y: y)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color.black.opacity(0.82))
        .clipped()
    }
}
