import AppKit
import SQLite3

/// How much of its quota each agent app says has been used, read from what the app itself keeps on
/// this Mac. Nothing here goes online: an app that keeps no reading on disk is shown as such, unless
/// the person switched on its fetch in Settings, which `UsageFetch` and `UsageCenter` handle.
///
/// - Codex writes a rate-limit snapshot into the session log of every turn, under `~/.codex/sessions`:
///   one or two windows (5-hour, weekly) with the share used and when each resets, the credits balance
///   and the plan. A limit of its own for one model comes with its own name.
/// - Grok Bot keeps its last weekly reading in `weekly-usage.cache` among its persisted slices.
/// - Cursor stores the plan name only. Claude Code and Antigravity store no current usage at all.
struct UsageReport: Equatable {
    let source: Source
    var plan: String?
    var meters: [UsageMeter] = []
    /// A balance, already in words, such as "1,250 credits left".
    var credits: String?
    /// Further lines in words, such as on-demand spending.
    var details: [String] = []
    /// How a fetch stands when it has not simply answered: under way, or why it failed.
    var note: String?
    /// An app whose usage Side Eye can fetch once the person switches that on in Settings.
    var canFetch = false
    /// The app reported that a limit has been reached.
    var limitReached = false
    /// When the app took the reading these numbers come from.
    var readAt: Date?

    var hasReading: Bool { !meters.isEmpty || credits != nil || !details.isEmpty }
}

struct UsageMeter: Equatable {
    /// "5-hour", "Weekly", or a model's own limit such as "Spark weekly".
    let label: String
    /// 0 to 100.
    let usedPercent: Double
    let resetsAt: Date?
}

enum UsageStore {
    /// Reads every app the person uses: one Side Eye finds data for and has not switched off.
    static func reports(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        defaults: UserDefaults? = .standard, now: Date = Date()) -> [UsageReport] {
        Source.allCases.filter { $0.isEnabled(in: defaults) && hasData($0, home: home) }
            .map { report(for: $0, home: home, now: now) }
    }

    static func report(for source: Source, home: URL, now: Date = Date()) -> UsageReport {
        switch source {
        case .codex: codex(home: home, now: now)
        case .grok: grok(home: home)
        case .cursor: UsageReport(source: .cursor, plan: cursorPlan(home: home), canFetch: true)
        case .claude, .antigravity: UsageReport(source: source, canFetch: true)
        }
    }

    private static func hasData(_ source: Source, home: URL) -> Bool {
        // The same folders as `Source.hasLocalData`, under the home given.
        let support = home.appending(path: "Library/Application Support")
        let folders: [URL] = switch source {
        case .codex: [home.appending(path: ".codex")]
        case .claude: [home.appending(path: ".claude"), support.appending(path: "Claude/claude-code-sessions")]
        case .cursor: [support.appending(path: "Cursor")]
        case .grok: [support.appending(path: "Grok Bot")]
        case .antigravity: [home.appending(path: AntigravityStore.folder)]
        }
        return folders.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Codex

    /// How many of the newest session logs to look through, and how much of the end of each.
    static let codexFiles = 8
    static let codexTail = 128 * 1024
    /// A weekly window lasts seven days, so an older log can hold nothing current.
    static let codexDays = 8

    static func codex(home: URL, now: Date) -> UsageReport {
        var report = UsageReport(source: .codex)
        let snapshots = codexLogs(home: home, now: now).flatMap { codexSnapshots(inTailOf: $0) }
        // The newest snapshot of each limit: Codex's own and any a single model has.
        var newest: [String: CodexSnapshot] = [:]
        for snapshot in snapshots where (newest[snapshot.limitID]?.time ?? .distantPast) < snapshot.time {
            newest[snapshot.limitID] = snapshot
        }
        guard let main = newest["codex"] ?? newest.values.max(by: { $0.time < $1.time }) else { return report }
        report.plan = main.limits.plan_type.map(planName)
        report.readAt = main.time
        report.credits = main.limits.credits.flatMap(creditsText)
        let ordered = [main] + newest.values.filter { $0.limitID != main.limitID }.sorted { $0.limitID < $1.limitID }
        for snapshot in ordered {
            let model = snapshot.limitID == main.limitID ? nil : (snapshot.limits.limit_name ?? snapshot.limitID)
            for window in [snapshot.limits.primary, snapshot.limits.secondary].compactMap({ $0 }) {
                guard let used = window.used_percent else { continue }
                let label = windowName(minutes: window.window_minutes)
                report.meters.append(UsageMeter(
                    label: model.map { "\($0) \(label.lowercased())" } ?? label,
                    usedPercent: min(100, max(0, used)),
                    resetsAt: window.resets_at.map { Date(timeIntervalSince1970: $0) }))
            }
            if snapshot.limits.rate_limit_reached_type != nil || snapshot.limits.spend_control_reached == true {
                report.limitReached = true
            }
        }
        return report
    }

    /// The newest session logs of the last week, newest first.
    private static func codexLogs(home: URL, now: Date) -> [URL] {
        let root = home.appending(path: ".codex/sessions")
        let calendar = Calendar(identifier: .gregorian)
        var files: [(URL, Date)] = []
        for day in 0..<codexDays {
            guard let date = calendar.date(byAdding: .day, value: -day, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let folder = root.appending(path: String(format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0))
            let names = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in names where url.pathExtension == "jsonl" {
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                files.append((url, modified ?? .distantPast))
            }
        }
        return files.sorted { $0.1 > $1.1 }.prefix(codexFiles).map(\.0)
    }

    struct CodexSnapshot {
        let time: Date
        let limits: CodexLimits
        var limitID: String { limits.limit_id ?? "codex" }
    }

    /// Every rate-limit snapshot in the last part of one session log.
    static func codexSnapshots(inTailOf url: URL) -> [CodexSnapshot] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        let start = size > UInt64(codexTail) ? size - UInt64(codexTail) : 0
        try? file.seek(toOffset: start)
        guard let data = try? file.readToEnd() else { return [] }
        return codexSnapshots(in: data)
    }

    /// The newest snapshot of each limit in `data`, read from the end, so a long log costs a few lines.
    static func codexSnapshots(in data: Data) -> [CodexSnapshot] {
        let marker = Data("\"rate_limits\"".utf8)
        let decoder = JSONDecoder()
        var result: [String: CodexSnapshot] = [:]
        let newline = UInt8(ascii: "\n")
        var end = data.endIndex
        // Every turn writes a snapshot; a few of the latest cover any limit that alternates with another.
        for _ in 0..<6 {
            guard let found = data.range(of: marker, options: .backwards, in: data.startIndex..<end) else { break }
            let start = data[..<found.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
            let stop = data[found.upperBound...].firstIndex(of: newline) ?? data.endIndex
            end = start
            let line = data[start..<stop]
            guard let entry = try? decoder.decode(CodexLine.self, from: Data(line)),
                  entry.payload?.type == "token_count", let limits = entry.payload?.rate_limits,
                  let stamp = entry.timestamp, let time = Self.isoDate(stamp) else { continue }
            let snapshot = CodexSnapshot(time: time, limits: limits)
            if result[snapshot.limitID] == nil { result[snapshot.limitID] = snapshot }
        }
        return Array(result.values)
    }

    private struct CodexLine: Decodable {
        let timestamp: String?
        let payload: Payload?
        struct Payload: Decodable {
            let type: String?
            let rate_limits: CodexLimits?
        }
    }

    struct CodexLimits: Decodable {
        let limit_id: String?
        let limit_name: String?
        let primary: Window?
        let secondary: Window?
        let credits: Credits?
        let plan_type: String?
        let rate_limit_reached_type: String?
        let spend_control_reached: Bool?

        struct Window: Decodable {
            let used_percent: Double?
            let window_minutes: Int?
            let resets_at: Double?
        }

        struct Credits: Decodable {
            let has_credits: Bool?
            let unlimited: Bool?
            let balance: String?
        }
    }

    private static func creditsText(_ credits: CodexLimits.Credits) -> String? {
        if credits.unlimited == true { return "Unlimited credits" }
        guard credits.has_credits == true, let balance = credits.balance.flatMap(Double.init) else { return nil }
        let number = NumberFormatter()
        number.numberStyle = .decimal
        number.maximumFractionDigits = 0
        return "\(number.string(from: NSNumber(value: balance.rounded(.down))) ?? "\(Int(balance))") credits left"
    }

    static func windowName(minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return "Usage" }
        if minutes == 7 * 24 * 60 { return "Weekly" }
        if minutes % (24 * 60) == 0 { return "\(minutes / (24 * 60))-day" }
        if minutes % 60 == 0 { return "\(minutes / 60)-hour" }
        return "\(minutes)-minute"
    }

    static func planName(_ raw: String) -> String {
        raw.split(whereSeparator: { $0 == "_" || $0 == " " }).map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    static func isoDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    // MARK: Grok Bot

    static func grok(home: URL) -> UsageReport {
        var report = UsageReport(source: .grok)
        let root = home.appending(path: "Library/Application Support/Grok Bot/sand-client-persistence")
        let slotURL = root.appending(path: DesktopProvider.grokBlobName("sand.client.slice.client-meta.account-slot"))
        // The account in a key is percent-encoded, as Grok Bot does and as the chat list reads it.
        guard let slot: Envelope<String> = decode(slotURL, maximumSize: 4096), !slot.value.isEmpty,
              let account = slot.value.addingPercentEncoding(withAllowedCharacters: DesktopProvider.componentCharacters)
        else { return report }
        let url = root.appending(path: DesktopProvider.grokBlobName("sand.client.slice.account.\(account).weekly-usage.cache"))
        guard let cache: Envelope<GrokWeekly> = decode(url, maximumSize: 65_536),
              let reading = cache.value.reading, let usage = reading.usage else { return report }
        report.plan = usage.grokPlanLabel
        report.readAt = reading.readAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        if let used = usage.percentUsed {
            report.meters.append(UsageMeter(label: "Weekly", usedPercent: min(100, max(0, used)),
                                            resetsAt: usage.nextResetMs.map { Date(timeIntervalSince1970: $0 / 1000) }))
        }
        if let cents = usage.prepaidBalanceCents {
            let money = NumberFormatter()
            money.numberStyle = .currency
            money.currencyCode = "USD"
            report.credits = "\(money.string(from: NSNumber(value: cents / 100)) ?? "$\(cents / 100)") prepaid left"
        }
        report.limitReached = usage.monthlyLimitReached == true || usage.wouldRefuseSend == true
        return report
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let value: Value
    }

    struct GrokWeekly: Decodable {
        let reading: Reading?
        struct Reading: Decodable {
            let usage: Usage?
            let readAtMs: Double?
        }
        struct Usage: Decodable {
            /// Grok Bot's own percentage, 0 to 100.
            let percentUsed: Double?
            let nextResetMs: Double?
            let grokPlanLabel: String?
            let prepaidBalanceCents: Double?
            let monthlyLimitReached: Bool?
            let wouldRefuseSend: Bool?
        }
    }

    private static func decode<T: Decodable>(_ url: URL, maximumSize: Int) -> T? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumSize,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: Cursor

    /// Cursor keeps the name of the plan, not how much of it is used.
    static func cursorPlan(home: URL) -> String? {
        let url = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        guard FileManager.default.fileExists(atPath: url.path), let database = ReadOnlySQLite.open(url) else { return nil }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = 'cursorAuth/stripeMembershipType' LIMIT 1"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        let plan = String(cString: text).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard !plan.isEmpty, plan.count <= 40 else { return nil }
        return planName(plan)
    }

    // MARK: The menu

    /// A Usage submenu: for each app, its windows with a bar, then its credits and plan.
    static func menu(_ reports: [UsageReport], now: Date = Date()) -> NSMenu {
        let menu = NSMenu(title: "Usage")
        menu.autoenablesItems = false
        fill(menu, reports, now: now)
        return menu
    }

    /// Replaces the items of `menu`, also while it is open, when a fetch answers.
    static func fill(_ menu: NSMenu, _ reports: [UsageReport], now: Date = Date()) {
        menu.removeAllItems()
        if reports.isEmpty {
            menu.addItem(info("No agent apps found"))
            return
        }
        for report in reports {
            menu.addItem(NSMenuItem.sectionHeader(title: report.source.name))
            for meter in report.meters {
                let item = info(meterText(meter, now: now))
                item.image = bar(meter.resetsAt.map { $0 < now } == true ? nil : meter.usedPercent)
                menu.addItem(item)
            }
            if report.limitReached { menu.addItem(info("Limit reached")) }
            if let credits = report.credits { menu.addItem(info(credits)) }
            for detail in report.details { menu.addItem(info(detail)) }
            if let note = report.note { menu.addItem(info(note, secondary: true)) }
            if let note = footnote(report, now: now) { menu.addItem(info(note, secondary: true)) }
            if !report.hasReading && report.note == nil && report.canFetch {
                menu.addItem(info("Settings → Apps can fetch it", secondary: true))
            }
        }
    }

    static func meterText(_ meter: UsageMeter, now: Date) -> String {
        guard let resets = meter.resetsAt else { return "\(meter.label): \(percentText(meter.usedPercent)) used" }
        if resets < now { return "\(meter.label): reset \(timeText(resets, now: now)), no reading since" }
        return "\(meter.label): \(percentText(meter.usedPercent)) used, resets \(timeText(resets, now: now))"
    }

    /// The plan, and when the numbers were read; for an app without a reading, that it keeps none.
    static func footnote(_ report: UsageReport, now: Date) -> String? {
        let plan = report.plan.map { $0.lowercased().hasSuffix("plan") ? $0 : "\($0) plan" }
        guard report.hasReading else {
            if report.note != nil { return plan }
            return [plan, "usage not stored on this Mac"].compactMap { $0 }.joined(separator: ", ").capitalizedFirst
        }
        let read = report.readAt.map { "as of \(timeText($0, now: now, saysAt: false))" }
        let parts = [plan, read].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ").capitalizedFirst
    }

    static func percentText(_ value: Double) -> String {
        if value > 0 && value < 1 { return "under 1%" }
        return "\(Int(value.rounded()))%"
    }

    /// "at 14:05" today, "Wed 14:05" within a week, "16 Dec" further away.
    static func timeText(_ date: Date, now: Date, saysAt: Bool = true) -> String {
        let calendar = Calendar.current
        let format = DateFormatter()
        if calendar.isDate(date, inSameDayAs: now) {
            format.setLocalizedDateFormatFromTemplate("jmm")
            return (saysAt ? "at " : "") + format.string(from: date)
        }
        if abs(date.timeIntervalSince(now)) < 6 * 24 * 3600 {
            format.setLocalizedDateFormatFromTemplate("EEEjmm")
        } else {
            format.setLocalizedDateFormatFromTemplate("dMMM")
        }
        return format.string(from: date)
    }

    static func info(_ title: String, secondary: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if secondary {
            item.attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)])
        }
        return item
    }

    /// A small gauge drawn as a template image, so it takes the menu's text colour. Nil draws an empty one.
    static func bar(_ percent: Double?) -> NSImage {
        let size = NSSize(width: 28, height: 6)
        let image = NSImage(size: size, flipped: false) { rect in
            let track = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            NSColor.black.withAlphaComponent(0.22).setFill()
            track.fill()
            if let percent, percent > 0 {
                var filled = rect
                filled.size.width = max(rect.height, rect.width * min(1, percent / 100))
                NSColor.black.setFill()
                NSBezierPath(roundedRect: filled, xRadius: 3, yRadius: 3).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
