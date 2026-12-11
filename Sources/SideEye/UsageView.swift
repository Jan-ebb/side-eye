import SwiftUI

/// The Usage tab: for each agent app, a band with its name and plan, then one line per quota window
/// with a bar, then credits and spending. An app whose usage has to be fetched offers its Show usage
/// switch right there. Every part has a fixed height, so the sidebar can size itself to the tab.
enum UsageLayout {
    static let header: CGFloat = 28
    static let meter: CGFloat = 44
    static let line: CGFloat = 20
    static let offer: CGFloat = 54
    /// Above the first and below the last line of a block.
    static let bodyPadding: CGFloat = 5
    static let empty: CGFloat = 88
    /// At or above this share a bar and its number turn amber.
    static let warning: Double = 80

    /// What a block holds under its band, in order.
    enum Item: Equatable {
        case meter(UsageMeter)
        case limit
        case credits(String)
        case detail(String)
        case note(String, failed: Bool)
        case offer
        case nothing
    }

    static func items(_ report: UsageReport, fetching: Bool) -> [Item] {
        var items = report.meters.map(Item.meter)
        if report.limitReached { items.append(.limit) }
        if let credits = report.credits { items.append(.credits(credits)) }
        items += report.details.map(Item.detail)
        if let note = report.note { items.append(.note(note, failed: !fetching)) }
        if !report.hasReading && report.note == nil {
            items.append(report.offersFetch ? .offer : .nothing)
        }
        return items
    }

    static func height(of item: Item) -> CGFloat {
        switch item {
        case .meter: meter
        case .offer: offer
        default: line
        }
    }

    static func blockHeight(_ report: UsageReport, fetching: Bool) -> CGFloat {
        header + 2 * bodyPadding + items(report, fetching: fetching).reduce(0) { $0 + height(of: $1) }
    }

    @MainActor
    static func listHeight(_ center: UsageCenter) -> CGFloat {
        let reports = center.shown
        guard !reports.isEmpty else { return empty }
        let blocks = reports.reduce(0) { $0 + blockHeight($1, fetching: center.running.contains($1.source)) }
        return min(blocks + CGFloat(reports.count - 1) * OverlayMetrics.groupGap + OverlayMetrics.listInset,
                   OverlayMetrics.maxListHeight)
    }

    /// "56%", or "<1%" for a sliver that is not nothing.
    static func percent(_ value: Double) -> String {
        if value > 0 && value < 1 { return "<1%" }
        return "\(Int(value.rounded()))%"
    }

    /// What is left of a window, as the apps that count down say it.
    static func left(_ used: Double) -> String {
        "\(percent(max(0, 100 - used))) left"
    }

    /// When a window starts again, in the words the sidebar uses for times.
    static func resetText(_ date: Date, now: Date) -> String {
        "Resets " + UsageStore.timeText(date, now: now)
    }

    /// The plan as the band shows it, beside the app's name: without the name repeated, and nothing
    /// when the plan is only the app's name, as Grok Bot's "Grok Bot Plan" is.
    static func plan(_ report: UsageReport) -> String? {
        guard var plan = report.plan?.trimmingCharacters(in: .whitespaces), !plan.isEmpty else { return nil }
        let name = report.source.name
        if plan.lowercased().hasPrefix(name.lowercased()) {
            plan = plan.dropFirst(name.count).trimmingCharacters(in: .whitespaces)
        }
        guard !plan.isEmpty, plan.lowercased() != "plan" else { return nil }
        return plan
    }

    /// How old a reading is, as the chat rows say it: "now", "4m", "2h", "3d".
    static func age(_ date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        if seconds < 3_600 { return "\(Int(seconds / 60))m" }
        if seconds < 86_400 { return "\(Int(seconds / 3_600))h" }
        return "\(Int(seconds / 86_400))d"
    }
}

struct UsageView: View {
    @ObservedObject var center: UsageCenter
    let colors: OverlayColors
    let now: Date
    /// Show usage was pressed for an app: the same as its switch in Settings.
    var showUsage: (Source) -> Void

    var body: some View {
        let reports = center.shown
        if reports.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("No agent apps found")
                    .font(.system(size: 14, weight: .semibold))
                Text("Usage shows here for the agent apps Side Eye watches.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(reports.enumerated()), id: \.element.source) { index, report in
                        UsageBlock(report: report, fetching: center.running.contains(report.source),
                                   colors: colors, now: now, showUsage: { showUsage(report.source) },
                                   retry: center.canRetry(report.source, now: now)
                                       ? { center.retry(report.source) } : nil)
                        if index < reports.count - 1 {
                            Color.clear.frame(height: OverlayMetrics.groupGap).accessibilityHidden(true)
                        }
                    }
                }
                .padding(.bottom, OverlayMetrics.listInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.never)
        }
    }
}

private struct UsageBlock: View {
    let report: UsageReport
    let fetching: Bool
    let colors: OverlayColors
    let now: Date
    let showUsage: () -> Void
    /// Try again beside a failed fetch's note; nil while asking or while the server has asked to wait.
    let retry: (() -> Void)?

    private let inset = OverlayMetrics.listInset + OverlayMetrics.rowInset

    var body: some View {
        VStack(spacing: 0) {
            band
            VStack(spacing: 0) {
                ForEach(Array(UsageLayout.items(report, fetching: fetching).enumerated()), id: \.offset) { _, item in
                    view(for: item)
                        .frame(height: UsageLayout.height(of: item))
                }
            }
            .padding(.vertical, UsageLayout.bodyPadding)
        }
        .accessibilityElement(children: .contain)
    }

    /// The app, its plan and how old the reading is, on a band like the Inbox's group headers.
    private var band: some View {
        HStack(spacing: 7) {
            SourceAppIcon(source: report.source, size: OverlayMetrics.sourceIconSize)
                .accessibilityHidden(true)
            Text(report.source.name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.primary)
                .accessibilityAddTraits(.isHeader)
            if let plan = UsageLayout.plan(report) {
                Text(plan)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if fetching {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Asking \(UsageFetch.destination(report.source))")
            } else if let readAt = report.readAt, report.hasReading {
                Text(UsageLayout.age(readAt, now: now))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(colors.tertiary)
                    .help("Read " + UsageStore.timeText(readAt, now: now))
                    .accessibilityLabel("Read " + UsageStore.timeText(readAt, now: now))
            }
        }
        .padding(.horizontal, inset)
        .frame(height: UsageLayout.header)
        .background {
            ZStack {
                colors.surface
                colors.primary.opacity(colors.dark ? 0.05 : 0.03)
            }
            .overlay(alignment: .top) { colors.divider.frame(height: 1).opacity(0.7) }
            .overlay(alignment: .bottom) { colors.divider.frame(height: 1).opacity(0.7) }
        }
    }

    @ViewBuilder
    private func view(for item: UsageLayout.Item) -> some View {
        switch item {
        case .meter(let meter):
            meterRow(meter)
        case .limit:
            line(Text("Limit reached").fontWeight(.semibold), color: colors.usageWarningText)
        case .credits(let text):
            line(Text(text).fontWeight(.medium), color: colors.body)
        case .detail(let text):
            line(Text(text), color: colors.secondary)
        case .note(let text, let failed):
            HStack(spacing: 6) {
                if failed {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(text)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.85)
                    .help(text)
                Spacer(minLength: 0)
                if failed, let retry {
                    Button(action: retry) {
                        Text("Try again")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(colors.primary)
                            .padding(.horizontal, 8)
                            .frame(height: 18)
                            .background(colors.primary.opacity(colors.dark ? 0.12 : 0.07), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Ask \(UsageFetch.destination(report.source)) again")
                    .accessibilityLabel("Try again")
                    .accessibilityHint("Asks \(UsageFetch.destination(report.source)) for \(report.source.name)’s usage again")
                }
            }
            .foregroundStyle(failed ? colors.usageWarningText : colors.secondary)
            .padding(.horizontal, inset)
        case .offer:
            offer
        case .nothing:
            line(Text("Usage not stored on this Mac"), color: colors.secondary)
        }
    }

    private func line(_ text: Text, color: Color) -> some View {
        HStack(spacing: 0) {
            text
                .font(.system(size: 12))
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, inset)
    }

    /// A window: its name, when it starts again and the share used, over a bar.
    private func meterRow(_ meter: UsageMeter) -> some View {
        let lapsed = meter.resetsAt.map { $0 < now } == true
        let share = lapsed ? 0 : min(100, max(0, meter.usedPercent))
        let warn = !lapsed && share >= UsageLayout.warning
        let reset = meter.resetsAt.map { lapsed ? "Reset, no reading since" : UsageLayout.resetText($0, now: now) }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(meter.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let reset {
                    Text(reset)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.tertiary)
                        .lineLimit(1)
                }
                // "used" in words: Antigravity, for one, shows what is left, and a bare 98% beside its 2%
                // reads as a disagreement.
                Group {
                    if lapsed {
                        Text("–")
                    } else {
                        Text(UsageLayout.percent(share))
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(warn ? colors.usageWarningText : colors.primary)
                        + Text(" used")
                            .font(.system(size: 12))
                            .foregroundStyle(colors.secondary)
                    }
                }
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .help(lapsed ? "Reset since this reading" : UsageLayout.left(share))
            }
            UsageBar(share: share, fill: warn ? colors.usageWarning : colors.secondary, track: colors.divider)
        }
        .padding(.horizontal, inset)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(meter.label)
        .accessibilityValue(lapsed ? "Reset, no reading since"
                            : "\(UsageLayout.percent(share)) used" + (reset.map { ", " + $0.lowercased() } ?? ""))
    }

    /// For an app whose fetch is off: what it would do, and the switch to do it.
    private var offer: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Usage not stored on this Mac")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.body)
                Text(UsageFetch.offerDetail(report.source))
                    .font(.system(size: 11))
                    .foregroundStyle(colors.tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(action: showUsage) {
                Text("Show usage")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.surface)
                    .padding(.horizontal, 11)
                    .frame(height: 24)
                    .background(colors.primary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(PreferencesView.usageFetchDetail(report.source))
            .accessibilityLabel("Show \(report.source.name) usage")
            .accessibilityHint(PreferencesView.usageFetchDetail(report.source))
        }
        .padding(.horizontal, inset)
    }
}

/// A thin rounded bar: the share used, filled from the left.
private struct UsageBar: View {
    let share: Double
    let fill: Color
    let track: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                if share > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(proxy.size.height, proxy.size.width * share / 100))
                }
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}
