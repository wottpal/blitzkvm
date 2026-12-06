import ApprovalKit
import SwiftUI

/// The review, as a system confirmation sheet: the question and its proof
/// scroll; a panel pinned above the tab bar holds the code, what approving
/// does and the answers, as Apple Pay holds the total and the confirm button.
struct ReviewLayout: View {
    let props: ReviewProps
    @State private var showsDetails = false

    private var c: ApprovalSummary { props.content }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Header(content: c)
                if let by = c.requestedBy { AskedFor(by: by, elsewhere: c.requestedElsewhere) }
                proof
                ledger
            }
            .frame(maxWidth: Review.width)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) { Panel(props: props) }
        .sheet(isPresented: $showsDetails) { DetailsSheet(content: c) }
    }

    // MARK: The proof

    /// What to judge: the command, the script's question, or the screen.
    @ViewBuilder
    private var proof: some View {
        switch c.kind {
        case Kind.sudo:
            let detail = SudoDetail(c.detail)
            Card {
                ClampedText(text: c.title, lines: 6, font: .callout.monospaced())
                if let rest = detail.rest { secondary(rest) }
            }
        case Kind.confirm:
            Card {
                ClampedText(text: c.title, lines: 6, font: .body.weight(.semibold))
                if let detail = c.detail { secondary(detail) }
            }
            .overlay(alignment: .leading) {
                Capsule().fill(.tint).frame(width: 4).padding(.vertical, 16).padding(.leading, 8)
                    .accessibilityHidden(true)
            }
        default:
            if let shot = props.screen {
                ScreenPicture(screen: shot, window: c.promptRect(in: shot.image.size), target: c.targetName)
            }
            if c.kind == Kind.onePassword, let likely = LikelyCommand(c.detail) {
                Card {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Probably requested by").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        if let chain = likely.chain {
                            Text(chain).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
                        }
                    }
                    ClampedText(text: likely.command, lines: 3, font: .callout.monospaced())
                }
            } else if c.kind == Kind.securityAgent {
                Card {
                    Text(c.title).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    if let detail = c.detail { secondary(detail) }
                }
            }
        }
    }

    private func secondary(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: The ledger

    /// Who asked and what the remote computer saw, one line each, as Apple
    /// Pay lists card and contact; everything else one tap away.
    private var ledger: some View {
        Ledger {
            if let need = c.password, props.canAnswer { PasswordRow(need: need, props: props) }
            if let who = c.requester {
                LedgerRow(label: "From") { Text(who).textSelection(.enabled) }
            }
            if !c.chain.isEmpty {
                LedgerRow(label: "Through") { Trail(chain: c.chain) }
            }
            if c.kind == Kind.sudo, let folder = SudoDetail(c.detail).folder {
                LedgerRow(label: "Folder") {
                    Text(folder).font(.subheadline.monospaced()).lineLimit(2).truncationMode(.middle)
                }
            }
            ForEach(shownFacts) { fact in
                LedgerRow(label: fact.label) { Text(fact.value) }
            }
            Button { showsDetails = true } label: {
                HStack {
                    Text("All Details")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the whole request, its processes and signatures.")
        }
    }

    /// The evidence as rows; the prompt's window is left out where the
    /// picture outlines it.
    private var shownFacts: [ApprovalSummary.Fact] {
        guard let shot = props.screen, c.promptRect(in: shot.image.size) != nil else { return c.evidence }
        return c.evidence.filter { $0.label != ApprovalSummary.dialogFact }
    }
}

private enum Review {
    /// The text column's widest, for the open iPhone Duo.
    static let width: CGFloat = 560
    static let card = RoundedRectangle(cornerRadius: 22, style: .continuous)

    /// The line beside the code: what to check (sudo, confirm), or what the
    /// JetKVM does on the screen.
    static func hint(_ c: ApprovalSummary) -> String {
        guard Kind.isTyping(c.kind) else { return "Approve only if \(c.targetName) shows this code." }
        if let need = c.password, !need.stored { return "No \(need.name) is stored yet: Approve asks for it first." }
        switch c.kind {
        case Kind.onePassword:
            return c.password == nil ? "The JetKVM clicks Authorize in the prompt." : "The JetKVM types your 1Password password into the prompt."
        case Kind.securityAgent: return "The JetKVM types your Mac password into the dialog."
        default: return "The JetKVM types your Mac password at the lock screen."
        }
    }

    /// "1Password password" → "1Password Password", for a control's title.
    static func titled(_ text: String) -> String {
        text.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

// MARK: Reading the remote daemon's detail

/// sudo's detail as the remote daemon writes it: "Run by …" (the trail
/// shows it) and "in <folder>"; other lines stay.
private struct SudoDetail {
    let folder: String?
    let rest: String?

    init(_ detail: String?) {
        let lines = (detail ?? "").split(separator: "\n").map(String.init)
        let folderLine = lines.first { $0.hasPrefix("in ") }
        folder = folderLine.map { String($0.dropFirst(3)) }
        let rest = lines.filter { !$0.hasPrefix("Run by ") && $0 != folderLine }.joined(separator: "\n")
        self.rest = rest.isEmpty ? nil : rest
    }
}

/// The 1Password detail's guess: "Probably requested by: <command>, as it
/// says itself (<chain>)".
private struct LikelyCommand {
    let command: String
    let chain: String?

    init?(_ detail: String?) {
        let prefix = "Probably requested by: "
        guard let line = detail?.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let rest = line.dropFirst(prefix.count)
        if rest.hasSuffix(")"), let marker = rest.range(of: ", as it says itself (", options: .backwards) {
            command = String(rest[..<marker.lowerBound])
            chain = String(rest[marker.upperBound...].dropLast())
        } else {
            command = String(rest)
            chain = nil
        }
    }
}

// MARK: Header

/// The kind as an app icon, the question, and where it came from: the top
/// of a system permission sheet.
private struct Header: View {
    let content: ApprovalSummary

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: content.symbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(content.question)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("\(content.kindName) · via \(content.brokerName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Unlock asks: which approver asked for it. Another device's ask is a
/// warning: someone else may want this computer open.
private struct AskedFor: View {
    let by: String
    let elsewhere: Bool

    var body: some View {
        if elsewhere {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Asked for on \(by), not on this iPhone.")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Color.orange.opacity(0.15), in: Review.card)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Warning: asked for on \(by), not on this iPhone.")
        } else {
            Label("Asked for on this iPhone.", systemImage: "person.crop.circle.badge.checkmark")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Cards and rows

private struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(16)
            .padding(.leading, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: Review.card)
    }
}

/// Rows on one card, with hairlines between them.
private struct Ledger<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider().padding(.leading, 16) }
                    row
                }
            }
        }
        .background(Color(.secondarySystemGroupedBackground), in: Review.card)
    }
}

/// A label and its value side by side, stacked at the accessibility sizes.
private struct LedgerRow<Value: View>: View {
    let label: String
    @ViewBuilder let value: Value
    @ScaledMetric(relativeTo: .subheadline) private var labelWidth: CGFloat = 84
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let stacked = type.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        layout {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: stacked ? nil : labelWidth, alignment: .leading)
            value.frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .accessibilityElement(children: .combine)
    }
}

/// The password the JetKVM types: a switch when it is stored, else a way
/// to store it.
private struct PasswordRow: View {
    let need: ApprovalSummary.Password
    let props: ReviewProps

    var body: some View {
        if need.stored {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Approving types your \(need.name)")
                    Text("Sealed to this request; only the JetKVM opens it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "key.fill").foregroundStyle(.tint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        } else {
            Button(action: props.addPassword) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Add \(Review.titled(need.name))…").foregroundStyle(.tint)
                        Text("Stored on this iPhone, behind Face ID.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "key").foregroundStyle(.tint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(props.busy != nil)
        }
    }
}

/// A text shown whole up to `lines` lines, and whole on one tap beyond.
private struct ClampedText: View {
    let text: String
    let lines: Int
    let font: Font
    @State private var expanded = false
    @State private var fullHeight: CGFloat = 0
    @State private var shownHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(font)
                .lineLimit(expanded ? nil : lines)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownHeight = $0 }
                .background(alignment: .topLeading) {
                    Text(text)
                        .font(font)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                }
            if expanded || fullHeight > shownHeight + 1 {
                Button(expanded ? "Show Less" : "Show All") {
                    withAnimation(reduceMotion ? nil : .snappy) { expanded.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
            }
        }
        // No language: commands and arguments are never hyphenated.
        .typesettingLanguage(Locale.Language(identifier: "zxx"))
    }
}

/// The processes a request came through, outermost first: "Ghostty › zsh
/// › sudo". Ad hoc signed and unsigned code is marked.
private struct Trail: View {
    /// As the request has it: the asking process first.
    let chain: [ApprovalSummary.ProcessLine]

    var body: some View {
        let path = Array(chain.reversed())
        Flow(spacing: 4, lineSpacing: 6) {
            ForEach(path) { row in
                HStack(spacing: 4) {
                    if row.id != path.first?.id {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    chip(row)
                }
            }
        }
    }

    private func chip(_ row: ApprovalSummary.ProcessLine) -> some View {
        let flagged = row.flagged
        return HStack(spacing: 4) {
            if flagged {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(flagged ? "\(row.name) · \(row.signer ?? "")" : row.name).lineLimit(1)
        }
        .font(.subheadline.weight(flagged ? .semibold : .regular))
        .padding(.horizontal, flagged ? 8 : 0)
        .padding(.vertical, flagged ? 2 : 0)
        .background(flagged ? Color.orange.opacity(0.18) : .clear, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(flagged ? "\(row.name), warning: \(row.signer ?? "")" : row.name)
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
        for (subview, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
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

/// The remote screen when the request came in, close on the prompt where
/// its window is known. A tap shows it whole, to zoom.
private struct ScreenPicture: View {
    let screen: ReviewProps.Screen
    let window: CGRect?
    let target: String
    @State private var enlarged = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let time = screen.taken.formatted(date: .omitted, time: .standard)
        Button { enlarged = true } label: {
            picture
                .overlay(alignment: .bottomLeading) {
                    Text(window == nil ? "\(target) at \(time)" : "The prompt on \(target) at \(time)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(10)
                }
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(10)
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(.primary.opacity(0.1)))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(window == nil ? "Screen of \(target) at \(time)" : "The prompt on \(target) at \(time)")
        .accessibilityHint("Shows the whole screen larger.")
        .fullScreenCover(isPresented: $enlarged) { ScreenViewer(image: screen.image, title: target) }
    }

    @ViewBuilder
    private var picture: some View {
        if let window {
            GeometryReader { geo in Crop(image: screen.image, focus: window, size: geo.size) }
                .frame(height: 190)
        } else {
            Image(uiImage: screen.image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 220)
                .background(.black)
        }
    }
}

/// The picture in a frame of `size`, as close on `focus` as one and a half times its
/// pixels allow, with `focus` outlined.
private struct Crop: View {
    let image: UIImage
    let focus: CGRect
    let size: CGSize

    var body: some View {
        let full = image.size
        let fill = max(size.width / full.width, size.height / full.height)
        let scale = max(fill, min(1.5, 0.5 * size.height / focus.height, 0.6 * size.width / focus.width))
        let x = min(0, max(size.width - full.width * scale, size.width / 2 - focus.midX * scale))
        let y = min(0, max(size.height - full.height * scale, size.height / 2 - focus.midY * scale))
        ZStack(alignment: .topLeading) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: full.width * scale, height: full.height * scale)
            RoundedRectangle(cornerRadius: 10 * scale + 4, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 2.5)
                .frame(width: focus.width * scale + 10, height: focus.height * scale + 10)
                .offset(x: focus.minX * scale - 5, y: focus.minY * scale - 5)
        }
        .offset(x: x, y: y)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(.black)
        .clipped()
    }
}

// MARK: The panel

/// The code, what approving does, and the answers; after the answer, how
/// it ended.
private struct Panel: View {
    let props: ReviewProps
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var c: ApprovalSummary { props.content }

    var body: some View {
        VStack(spacing: 12) {
            if let outcome = props.outcome {
                ended(outcome)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
            } else {
                code
                answers
            }
        }
        .padding(14)
        // Bounded, as system bars are: the content above keeps room to scroll.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: Review.width)
        .panelSurface()
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .snappy, value: props.outcome?.title)
    }

    private var code: some View {
        let stacked = type.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout {
            Text(Review.hint(c))
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            let codeLayout = stacked ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 4))
            codeLayout {
                CodeTiles(code: c.code)
                TimeLeft(expires: c.expires).font(.caption)
            }
        }
    }

    private var answers: some View {
        VStack(spacing: 10) {
            Button { props.approve(false) } label: {
                ActionLabel(title: "Approve", symbol: Biometrics.symbol, busy: props.busy == .approve)
            }
            .buttonStyle(.borderedProminent)
            let secondary = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            secondary {
                Button(role: .destructive, action: props.deny) {
                    ActionLabel(title: "Deny", symbol: "xmark", busy: props.busy == .deny)
                }
                .tint(.red)
                if c.canGrant {
                    Button { props.approve(true) } label: {
                        ActionLabel(title: "Allow 10 Min", symbol: "timer", busy: props.busy == .grant)
                    }
                    .accessibilityLabel("Approve for 10 minutes")
                    .tint(.accentColor)
                }
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .disabled(props.busy != nil)
    }

    private func ended(_ outcome: RequestOutcome) -> some View {
        VStack(spacing: 6) {
            Image(systemName: outcome.symbol)
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(outcome.tint)
                .accessibilityHidden(true)
            Text(outcome.title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let note = props.note {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

/// The two digits as one-time-code boxes, the way iOS shows a code to
/// compare.
private struct CodeTiles: View {
    let code: String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                Text(String(digit))
                    .font(.title.weight(.semibold))
                    .fontDesign(.rounded)
                    .monospacedDigit()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Code \(code.map(String.init).joined(separator: " "))")
    }
}

private struct ActionLabel: View {
    let title: String
    let symbol: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            // The spinner takes the symbol's place: the button keeps its size.
            Image(systemName: symbol)
                .opacity(busy ? 0 : 1)
                .overlay { if busy { ProgressView().controlSize(.small) } }
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
        }
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity)
    }
}

private extension View {
    /// The panel floats over the content: Liquid Glass where there is, a
    /// material card before.
    @ViewBuilder
    func panelSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 34, style: .continuous)
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .shadow(color: .black.opacity(0.15), radius: 18, y: 6)
        }
    }
}

// MARK: All details

/// Everything the request says, whole and selectable.
private struct DetailsSheet: View {
    let content: ApprovalSummary
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let c = content
        NavigationStack {
            List {
                Section("Request") {
                    Text(c.title)
                        .font(c.kind == Kind.sudo ? .callout.monospaced() : .body)
                        .textSelection(.enabled)
                    if let detail = c.detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                if c.requester != nil || !c.chain.isEmpty {
                    Section {
                        if let who = c.requester { LabeledContent("User", value: who) }
                        ForEach(c.chain) { ProcessDetail(row: $0) }
                    } header: {
                        Text("Processes")
                    } footer: {
                        Text("The asking process first.")
                    }
                }
                if !c.evidence.isEmpty {
                    Section("Seen on the Screen") {
                        ForEach(c.evidence) { LabeledContent($0.label, value: $0.value) }
                    }
                }
                Section {
                    LabeledContent("Computer", value: c.targetName)
                    LabeledContent("JetKVM", value: c.brokerName)
                    LabeledContent("Kind", value: c.kindName)
                    LabeledContent("Code", value: c.code)
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// A process with its whole path and arguments.
private struct ProcessDetail: View {
    let row: ApprovalSummary.ProcessLine

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.name).font(.body.weight(.semibold))
                Text(verbatim: "pid \(row.pid)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if let signer = row.signer {
                Label(signer, systemImage: row.trusted ? "checkmark.seal" : "exclamationmark.triangle.fill")
                    .font(.footnote.weight(row.trusted ? .regular : .semibold))
                    .foregroundStyle(row.trusted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            }
            if let path = row.path {
                Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let args = row.arguments {
                Text(args).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }
}
