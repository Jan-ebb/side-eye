import SwiftUI

/// The board as one list you zoom into: a verdict for each chat, then one line, then everything. The rows
/// keep their identity while the list changes, so they slide to their new place.
struct ZoomView: View {
    let controller: BoardController
    let list: ZoomList
    @ObservedObject var board: BoardModel
    let selectedID: String?
    /// False when briefs are off: there are no verdicts, and the list says how to get them.
    let briefed: Bool
    let colors: OverlayColors
    let now: Date

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Everything that moves rows about.
    private struct Shape: Equatable {
        var ids: [String]
        var depth: ZoomDepth
        var own: [String: ZoomDepth]
        var only: ZoomStatus?
        var scroll: ZoomScroll
        var selected: String?
    }

    private var shape: Shape {
        Shape(ids: list.chats.map(\.id), depth: board.depth, own: board.ownDepth, only: board.only,
              scroll: board.scroll, selected: selectedID)
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    content.animation(motion, value: shape)
                }
                .coordinateSpace(.named(Self.space))
                .onChange(of: geometry.size.height, initial: true) { _, height in controller.zoomFrames.height = height }
                .onChange(of: shape) { old, new in follow(proxy, from: old, to: new) }
            }
        }
    }

    // MARK: List

    private enum Item: Identifiable {
        case heading(ZoomSection)
        case chat(ZoomChat)

        var id: String {
            switch self {
            case .heading(let section): ZoomView.heading(section.id)
            case .chat(let chat): chat.id
            }
        }
    }

    private var items: [Item] {
        list.sections.flatMap { [Item.heading($0)] + $0.chats.map(Item.chat) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !briefed { offer }
            if list.sections.isEmpty {
                Text(board.filter?.isEmpty == false ? "No matches." : list.hidden == 0 ? "That’s everything"
                     : board.only == .needsYou ? "Nothing needs you" : "None right now")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(colors.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 90)
                    .padding(.bottom, 30)
            }
            ForEach(items) { item in
                switch item {
                case .heading(let section): heading(section)
                case .chat(let chat): row(chat)
                }
            }
            if let only = board.only, list.hidden > 0 {
                Button { controller.show(only: only) } label: {
                    Text("Show the other \(list.hidden)")
                        .font(.system(size: 13))
                        .foregroundStyle(colors.secondary)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: list.sections.isEmpty ? .infinity : nil)
                .padding(.top, 14)
                .padding(.horizontal, 12)
            }
        }
        // Narrow enough that a verdict and its chat's name read as one line.
        .frame(maxWidth: 800, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        // Room for the floating notices, and to bring the last project's heading up.
        .padding(.bottom, 72)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listScrollEnds()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
            controller.zoomFrames.rows[Self.whole] = $0
        }
    }

    private var offer: some View {
        HStack(spacing: 12) {
            Text("Codex writes the verdicts, and briefs are off. Until then you see each chat’s own summary.")
                .font(.system(size: 13))
                .foregroundStyle(colors.secondary)
            ZoomButton(title: "Open Settings", colors: colors) { controller.perform(.settings) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func heading(_ section: ZoomSection) -> some View {
        Text(section.title)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(colors.secondary)
            .padding(.horizontal, 12)
            .padding(.top, section.id == list.sections.first?.id ? 4 : 24)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .id(Self.heading(section.id))
    }

    private func row(_ chat: ZoomChat) -> some View {
        ZoomRow(controller: controller, chat: chat, depth: board.depth(of: chat.id), opened: board.ownDepth[chat.id] != nil,
                focused: chat.id == selectedID, marked: board.marked.contains(chat.id),
                only: board.only, colors: colors, now: now)
            .background(alignment: .top) { Color.clear.frame(height: 1).id(Self.top(chat.id)) }
            .id(chat.id)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
                controller.zoomFrames.rows[chat.id] = $0
            }
            .transition(.opacity)
    }

    // MARK: Scrolling

    static let space = "zoom-list"
    static let whole = "zoom-whole"
    static func heading(_ id: String) -> String { "zoom-heading-" + id }
    static func top(_ id: String) -> String { "zoom-top-" + id }

    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.22) }

    private func follow(_ proxy: ScrollViewProxy, from old: Shape, to new: Shape) {
        let target: ZoomScroll.Target = old.scroll != new.scroll ? new.scroll.target
            : old.selected != new.selected ? .reveal : .keep
        let frames = controller.zoomFrames
        let ids = Set(new.ids)
        frames.rows = frames.rows.filter { ids.contains($0.key) || $0.key == Self.whole }
        switch target {
        case .top:
            withAnimation(motion) { proxy.scrollTo(ListScroll.top, anchor: .top) }
        case .project(let id):
            let first = id == list.sections.first?.id
            withAnimation(motion) { proxy.scrollTo(first ? ListScroll.top : Self.heading(id), anchor: .top) }
        case .keep:
            // At the top the list stays at the top. Below it, the chat you are on, or the first one you
            // can see, holds its place while the rows around it grow and shrink.
            guard frames.height > 0, let whole = frames.rows[Self.whole], whole.minY < -8 else { return }
            func seen(_ id: String?) -> CGRect? {
                id.flatMap { frames.rows[$0] }.flatMap { $0.maxY > 0 && $0.minY < frames.height ? $0 : nil }
            }
            guard let id = seen(new.selected) != nil ? new.selected : new.ids.first(where: { seen($0) != nil }),
                  let row = seen(id) else { return }
            withAnimation(motion) {
                proxy.scrollTo(Self.top(id), anchor: UnitPoint(x: 0, y: row.minY / frames.height))
            }
        case .reveal:
            guard let id = new.selected else { return }
            if id == new.ids.first {
                withAnimation(motion) { proxy.scrollTo(ListScroll.top, anchor: .top) }
                return
            }
            withAnimation(motion) { proxy.scrollTo(id) }
            // A chat taller than the window shows its beginning, which is only known once it is laid out.
            DispatchQueue.main.async {
                guard let row = frames.rows[id], row.height > frames.height || row.minY < 0 else { return }
                withAnimation(motion) { proxy.scrollTo(Self.top(id), anchor: .top) }
            }
        }
    }
}

// MARK: - Row

private struct ZoomRow: View {
    let controller: BoardController
    let chat: ZoomChat
    let depth: ZoomDepth
    /// Opened by hand, so it shows its buttons.
    let opened: Bool
    let focused: Bool
    let marked: Bool
    let only: ZoomStatus?
    let colors: OverlayColors
    let now: Date

    @State private var hovered = false

    /// What you have seen stays one line until you open it.
    private var showsLine: Bool {
        depth == .line ? chat.status != .seen || opened : depth == .verdict && only == .needsYou
    }
    private var showsAnswers: Bool { !chat.answers.isEmpty && (depth != .verdict || only == .needsYou) }
    private static let iconSize: CGFloat = 17
    private static let gap: CGFloat = 11

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let flags = NSEvent.modifierFlags
                if flags.contains(.command) || flags.contains(.shift) {
                    controller.click(chat.id, command: flags.contains(.command), shift: flags.contains(.shift))
                } else {
                    controller.tapZoom(chat.id)
                }
            } label: {
                head.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(chat.verdict)
            .accessibilityValue([chat.status.title, chat.title, chat.row.session.source.name, chat.project, marked ? "Marked" : nil]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(depth == .all ? "Closes this chat" : "Shows more")
            .accessibilityAddTraits(focused || marked ? .isSelected : [])
            Group {
                if showsLine, let line = chat.line {
                    lineText(line, bold: chat.notes?.key ?? "")
                        .font(.system(size: 13.5))
                        .foregroundStyle(colors.secondary)
                        .padding(.bottom, 7)
                }
                if depth == .all, let story = chat.story, !story.isEmpty {
                    Text(story)
                        .font(.system(size: 14))
                        .foregroundStyle(colors.primary)
                        .padding(.bottom, 8)
                }
                if depth == .all, let picture = chat.notes?.picture, picture.kind != .none {
                    ZoomPicture(picture: picture, colors: colors).padding(.top, 2).padding(.bottom, 12)
                }
                if showsAnswers { answers }
                if depth == .all { points }
                if opened && depth != .verdict { buttons }
            }
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 640, alignment: .leading)
            // Under the verdict, so the icons have a column of their own.
            .padding(.leading, Self.iconSize + Self.gap)
            .transition(.opacity)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if marked || focused {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(marked ? colors.accent.opacity(colors.dark ? 0.20 : 0.12) : colors.inset)
            } else if hovered {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(colors.inset.opacity(0.55))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { controller.focus(chat.id) }
        .onHover { hovered = $0 }
        .help([chat.row.session.title, chat.status.title, chat.row.session.source.name, chat.row.timestampDescription]
            .compactMap { $0 }.joined(separator: "\n"))
    }

    // MARK: Head

    private var head: some View {
        let subject = chat.subject
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            verdict.layoutPriority(1)
            Spacer(minLength: 0)
            // A long verdict takes a second line before it squeezes the name out.
            Text(subject).font(.system(size: 11.5)).foregroundStyle(colors.secondary).lineLimit(1)
                .frame(minWidth: subject.isEmpty ? 0 : 110, maxWidth: 230, alignment: .trailing)
            // Codex's icon is a small cloud on a large tile: drawn larger and cut to the size of the others.
            SourceAppIcon(source: chat.row.session.source, size: chat.row.session.source == .codex ? 23 : 16)
                .frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .opacity(chat.status == .seen ? 0.6 : 1)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3.5 }
        }
        // Room above and below a verdict that takes two lines; a single one has it from the height.
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
    }

    private var verdict: some View {
        HStack(alignment: .firstTextBaseline, spacing: Self.gap) {
            Group {
                if marked {
                    // Square, so it isn't taken for a status.
                    Image(systemName: "checkmark.square.fill").font(.system(size: 15)).foregroundStyle(colors.accent)
                        .frame(width: Self.iconSize, height: Self.iconSize)
                } else {
                    ZoomStatusIcon(status: chat.status, size: Self.iconSize, colors: colors)
                }
            }
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - (chat.needsYou ? 2.5 : 3.5) }
            Text(chat.verdict)
                .font(font)
                .tracking(chat.needsYou ? -0.2 : 0)
                // Grey you have seen; opened, it is read like any other.
                .foregroundStyle(chat.status == .seen && depth != .all && !opened ? colors.secondary : colors.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var font: Font {
        switch chat.status {
        case .needsYou: .system(size: 17, weight: .bold)
        case .toCheck, .new: .system(size: 14.5, weight: .semibold)
        case .working: .system(size: 14.5, weight: .medium)
        case .seen: .system(size: 14.5)
        }
    }

    private func lineText(_ line: String, bold key: String) -> Text {
        guard !key.isEmpty, let range = line.range(of: key, options: .caseInsensitive) else { return Text(line) }
        return Text(line[..<range.lowerBound])
            + Text(line[range]).fontWeight(.semibold).foregroundStyle(colors.primary)
            + Text(line[range.upperBound...])
    }

    // MARK: Below the verdict

    private var answers: some View {
        HStack(spacing: 7) {
            ForEach(chat.answers, id: \.self) { answer in
                ZoomButton(title: answer, prominent: true, colors: colors) { controller.answer(answer, chat.row) }
                    .help("Copies “\(answer)” and opens the chat, where you paste it")
            }
        }
        .padding(.top, 2)
        .padding(.bottom, 10)
    }

    private var points: some View {
        let watch = chat.notes?.watch ?? []
        return VStack(alignment: .leading, spacing: 9) {
            group(.needsYou, "Needs you", watch.filter { $0.stuck && chat.needsYou }.map { ($0.head, $0.detail) })
            group(.toCheck, "Look out for", watch.filter { !($0.stuck && chat.needsYou) }.map { ($0.head, $0.detail) })
            group(.new, "Done", (chat.notes?.done ?? []).map { ($0.head, $0.detail) })
            footer.font(.system(size: 11.5)).foregroundStyle(colors.secondary).padding(.top, 2)
        }
        .padding(.bottom, 10)
    }

    /// The icon in front of each point says what kind it is, so there is no heading to read.
    @ViewBuilder
    private func group(_ status: ZoomStatus, _ kind: String, _ points: [(head: String, detail: String)]) -> some View {
        ForEach(Array(points.enumerated()), id: \.offset) { _, point in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ZoomStatusIcon(status: status, size: 13, colors: colors)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                VStack(alignment: .leading, spacing: 1) {
                    Text(point.head).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(colors.primary)
                    Text(point.detail).font(.system(size: 13)).foregroundStyle(colors.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(kind): \(point.head). \(point.detail)")
        }
    }

    /// When the chat last said something and how far the work got. Without notes it says why there are none.
    private var footer: some View {
        let ago = chat.row.timestamp.map {
            var style = Date.RelativeFormatStyle(presentation: .named)
            style.locale = Locale(identifier: "en_US")
            return now.timeIntervalSince($0) < 60 ? "just now" : $0.formatted(style)
        }
        return HStack(spacing: 14) {
            if let ago { Label(ago, systemImage: "clock") }
            if let reach = chat.notes?.reach, let symbol = reach.symbol { Label(reach.label, systemImage: symbol) }
            if chat.notes == nil, controller.briefs.isEnabled { Text("Codex has no notes on this turn yet") }
        }
        .labelStyle(ZoomLabelStyle())
    }

    private var buttons: some View {
        HStack(spacing: 7) {
            ZoomButton(title: "Open chat", colors: colors) {
                controller.focus(chat.id)
                controller.perform(.open)
            }
            ZoomButton(title: "Archive", colors: colors) {
                controller.focus(chat.id)
                controller.perform(.archive)
            }
        }
        .padding(.top, 2)
        .padding(.bottom, 10)
    }
}

// MARK: - Bar

/// How much of every chat the list shows, with its keys beside it.
struct ZoomDepthPicker: View {
    let depth: ZoomDepth
    let colors: OverlayColors
    let set: (ZoomDepth) -> Void

    var body: some View {
        HStack(spacing: 2) {
            KeyCap(key: "←", colors: colors).padding(.leading, 4).padding(.trailing, 3)
            ForEach(ZoomDepth.allCases) { option in
                let on = option == depth
                Button { set(option) } label: {
                    Text(option.title)
                        .font(.system(size: 12, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? colors.primary : colors.secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(on ? (colors.dark ? colors.divider : Color.white) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            KeyCap(key: "→", colors: colors).padding(.leading, 3).padding(.trailing, 4)
        }
        .padding(2)
        .background(colors.inset, in: RoundedRectangle(cornerRadius: 7))
        .fixedSize()
        .help("How much of every chat to show (← and →)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("How much to show")
    }
}

/// How many chats there are of each status: what is going on in one look, and what the icons mean. A click
/// leaves only those chats.
struct ZoomStatusBar: View {
    let statuses: [ZoomStatus]
    let only: ZoomStatus?
    let colors: OverlayColors
    let show: (ZoomStatus) -> Void

    var body: some View {
        // Without the words where they don't fit.
        ViewThatFits(in: .horizontal) {
            row(words: true)
            row(words: false)
        }
    }

    private func row(words: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(ZoomStatus.allCases) { status in
                let count = statuses.count { $0 == status }
                if count > 0 || only == status { button(status, count: count, words: words) }
            }
        }
        .fixedSize()
    }

    private func button(_ status: ZoomStatus, count: Int, words: Bool) -> some View {
        let on = only == status
        return Button { show(status) } label: {
            HStack(spacing: 6) {
                ZoomStatusIcon(status: status, size: 14, colors: colors)
                Text(words ? "\(count) \(status.label(count))" : "\(count)")
                    .font(.system(size: 12, weight: on || status == .needsYou ? .semibold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(on || status == .needsYou ? colors.primary : colors.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(on ? colors.divider : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(on ? "Show every chat" : "Show only these: \(status.title)" + (status == .needsYou ? " (⇧N)" : ""))
        .accessibilityLabel("\(count) \(status.label(count))")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - Parts

/// What is going on in a chat. Each status has its own shape as well as its colour, and only an agent at work
/// moves.
struct ZoomStatusIcon: View {
    let status: ZoomStatus
    let size: CGFloat
    let colors: OverlayColors

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch status {
            case .needsYou:
                symbol("exclamationmark.circle.fill").foregroundStyle(colors.attentionInk, colors.attention)
            case .toCheck:
                symbol("exclamationmark.triangle.fill", scale: 0.9).foregroundStyle(colors.surface, colors.body)
            case .new:
                symbol("checkmark.circle.fill").foregroundStyle(colors.surface, colors.fresh)
            case .working:
                let line = max(2, size * 0.15)
                ZStack {
                    Circle().strokeBorder(colors.busy.opacity(0.25), lineWidth: line)
                    SpinningHalfDisc(color: colors.busy, turns: !reduceMotion, arc: line)
                }
                .padding(size * 0.04)
            case .seen:
                symbol("checkmark", scale: 0.66).foregroundStyle(colors.tertiary)
            }
        }
        .frame(width: size, height: size)
        // The ring is a view of its own, which would keep a click from the row.
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func symbol(_ name: String, scale: CGFloat = 1) -> some View {
        Image(systemName: name)
            .symbolRenderingMode(.palette)
            .font(.system(size: size * 0.88 * scale, weight: .semibold))
    }
}

private struct ZoomLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11, weight: .medium))
            configuration.title
        }
    }
}

private struct ZoomButton: View {
    let title: String
    var prominent = false
    let colors: OverlayColors
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
            .font(.system(size: 12.5, weight: prominent ? .semibold : .medium))
            .foregroundStyle(prominent ? colors.surface : colors.primary)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(prominent ? colors.primary : colors.surface, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(prominent ? .clear : colors.divider) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

private struct ZoomMeter: View {
    let share: Double
    let height: CGFloat
    /// The part that is missing, where there is a whole.
    var track = true
    let colors: OverlayColors

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                if track { Capsule().fill(colors.divider) }
                Capsule().fill(colors.primary).frame(width: max(height, geometry.size.width * share))
            }
        }
        .frame(height: height)
    }
}

private struct ZoomPicture: View {
    let picture: ChatNotes.Picture
    let colors: OverlayColors

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !picture.title.isEmpty {
                Text(picture.title).font(.system(size: 11.5)).foregroundStyle(colors.secondary)
            }
            let most = picture.rows.compactMap(\.value).max() ?? 1
            ForEach(Array(picture.rows.enumerated()), id: \.offset) { _, row in
                if picture.kind == .compare, let value = row.value {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(row.label).foregroundStyle(colors.primary)
                            Spacer(minLength: 12)
                            Text(amount(value, of: row.of)).fontWeight(.semibold).monospacedDigit().foregroundStyle(colors.primary)
                        }
                        .font(.system(size: 13))
                        ZoomMeter(share: value / (row.of ?? most), height: 9, track: row.of != nil, colors: colors)
                    }
                } else {
                    HStack(spacing: 9) {
                        Image(systemName: row.ok == true ? "checkmark" : "circle")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 14)
                            .accessibilityLabel(row.ok == true ? "Done" : "Not done")
                        Text(row.label).font(.system(size: 13, weight: row.ok == true ? .regular : .semibold))
                    }
                    // What is missing stands out, not what is finished.
                    .foregroundStyle(row.ok == true ? colors.secondary : colors.primary)
                }
            }
        }
        .frame(maxWidth: 400, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func amount(_ value: Double, of total: Double?) -> String {
        func number(_ value: Double) -> String { value.formatted(.number.locale(Locale(identifier: "en_US"))) }
        if total == 100 { return number(value) + "%" }
        if let total { return "\(number(value)) of \(number(total))" }
        return picture.unit.isEmpty ? number(value) : "\(number(value)) \(picture.unit)"
    }
}

