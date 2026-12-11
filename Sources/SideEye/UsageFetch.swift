import AppKit
import Combine
import CommonCrypto
import Security
import SQLite3

/// The three apps whose usage only their servers know: Claude Code, Cursor and Antigravity. Each fetch is
/// off until the person switches it on under Settings → Apps, and nothing here runs while it is off: no
/// Keychain read, no request.
///
/// - Claude Code: Claude Code's sign-in, read from the Keychain item it keeps it in, goes to Anthropic's
///   usage address, the one Claude Code's own `/usage` reads.
/// - Cursor: Cursor's sign-in from its settings database, which Cursor encrypts with a key it keeps in the
///   Keychain, goes to Cursor's server for the current billing period's usage.
/// - Antigravity: Antigravity's own server on this Mac, at 127.0.0.1, is asked for the quota of each
///   model, with the local token Antigravity writes for its window. Side Eye contacts nothing outside this
///   Mac for it; Antigravity may ask Google.
///
/// Tokens stay in memory, are sent only to the app's own address, and are never printed or logged.
enum UsageFetch {
    static let sources: [Source] = [.claude, .cursor, .antigravity]

    static func key(_ source: Source) -> String { "usageFetch." + source.rawValue }

    static func isOn(_ source: Source, in defaults: UserDefaults?) -> Bool {
        sources.contains(source) && (defaults?.bool(forKey: key(source)) ?? false)
    }

    /// Where each fetch goes, in the words Settings and the menu use.
    /// What the Usage tab says a fetch would do, under its Show usage button.
    static func offerDetail(_ source: Source) -> String {
        switch source {
        case .claude: "Asks Anthropic with Claude Code’s sign-in"
        case .cursor: "Asks Cursor with its saved sign-in"
        case .antigravity: "Asks Antigravity on this Mac, nothing else"
        default: "Asks \(source.name)"
        }
    }

    static func destination(_ source: Source) -> String {
        switch source {
        case .claude: "Anthropic"
        case .cursor: "Cursor"
        default: "Antigravity"
        }
    }

    enum Failure: Error, Equatable {
        case message(String)
        /// The token was refused. Read it again: the app may have renewed it since.
        case refused(String)
        /// The server asked Side Eye to slow down.
        case wait(String)

        var text: String {
            switch self {
            case .message(let text), .refused(let text), .wait(let text): text
            }
        }
    }

    /// One answer: the report, and the token to keep in memory for the next fetch.
    struct Answer: Sendable {
        var report: UsageReport
        var token: String?
    }

    static let timeout: TimeInterval = 10

    /// A session that keeps nothing: no cookies, no cache, no stored credentials.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    static func fetch(_ source: Source, token: String?, home: URL, now: Date) async throws -> Answer {
        switch source {
        case .claude: try await claude(token: token, now: now)
        case .cursor: try await cursor(token: token, home: home, now: now)
        case .antigravity: try await antigravity(home: home, now: now)
        default: throw Failure.message("Side Eye cannot fetch this app’s usage")
        }
    }

    // MARK: Claude Code

    static let claudeKeychainService = "Claude Code-credentials"
    static let claudeUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    struct ClaudeCredentials {
        let token: String
        let expiresAt: Date?
        let plan: String?
    }

    static func claude(token cached: String?, now: Date) async throws -> Answer {
        var credentials: ClaudeCredentials? = nil
        var token = cached
        if token == nil {
            credentials = try claudeCredentials()
            token = credentials?.token
        }
        if let expiry = credentials?.expiresAt, expiry < now {
            throw Failure.refused("Claude Code’s sign-in expired, run Claude Code to renew it")
        }
        guard let token else { throw Failure.message("Claude Code is not signed in on this Mac") }
        var request = URLRequest(url: claudeUsageURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await send(request, to: "Anthropic", signIn: "Claude Code’s sign-in")
        var report = try claudeReport(data, now: now)
        report.plan = credentials?.plan
        return Answer(report: report, token: token)
    }

    /// Claude Code keeps its sign-in as JSON in one Keychain item, which it reads and writes with macOS's
    /// `security` tool. Side Eye reads it the same way: the item always lets that tool in. Read directly,
    /// macOS asked again each time Claude Code renewed its sign-in, since the renewal drops the code
    /// hash a person allowed from the item's partition list. Only called with Show usage switched on.
    static func claudeCredentials() throws -> ClaudeCredentials {
        try claudeCredentials(from: securityToolPassword(service: claudeKeychainService, app: "Claude Code"))
    }

    static func claudeCredentials(from data: Data) throws -> ClaudeCredentials {
        struct Stored: Decodable {
            let claudeAiOauth: OAuth?
            struct OAuth: Decodable {
                let accessToken: String?
                let expiresAt: Double?
                let subscriptionType: String?
            }
        }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), let oauth = stored.claudeAiOauth
        else { throw Failure.message("Claude Code is not signed in to a Claude plan on this Mac") }
        // Started from the Claude app, Claude Code can be handed a sign-in that it keeps in memory,
        // leaving this item with the plan but an empty token.
        guard let token = oauth.accessToken, !token.isEmpty
        else { throw Failure.message("Claude Code keeps no sign-in of its own on this Mac to ask with") }
        return ClaudeCredentials(token: token,
                                 expiresAt: oauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) },
                                 plan: oauth.subscriptionType.map(UsageStore.planName))
    }

    struct ClaudeUsage: Decodable {
        let five_hour: Window?
        let seven_day: Window?
        let seven_day_opus: Window?
        let seven_day_sonnet: Window?
        let extra_usage: Extra?
        let limits: [Limit]?

        struct Window: Decodable {
            /// 0 to 100.
            let utilization: Double?
            let resets_at: String?
        }
        struct Extra: Decodable {
            let is_enabled: Bool?
            let utilization: Double?
        }
        struct Limit: Decodable {
            let group: String?
            let percent: Double?
            let resets_at: String?
            let scope: Scope?
            struct Scope: Decodable {
                let model: Named?
            }
            struct Named: Decodable {
                let display_name: String?
            }
        }
    }

    static func claudeReport(_ data: Data, now: Date) throws -> UsageReport {
        guard let usage = try? JSONDecoder().decode(ClaudeUsage.self, from: data) else {
            throw Failure.message("Anthropic’s answer was not in a form Side Eye knows")
        }
        var report = UsageReport(source: .claude, readAt: now)
        report.canFetch = true
        let windows: [(String, ClaudeUsage.Window?)] = [
            ("5-hour", usage.five_hour), ("Weekly", usage.seven_day),
            ("Opus weekly", usage.seven_day_opus), ("Sonnet weekly", usage.seven_day_sonnet),
        ]
        for (label, window) in windows {
            guard let used = window?.utilization else { continue }
            report.meters.append(UsageMeter(label: label, usedPercent: min(100, max(0, used)),
                                            resetsAt: window?.resets_at.flatMap(UsageStore.isoDate)))
        }
        // Limits a single model has, beyond those named above.
        for limit in usage.limits ?? [] {
            guard let model = limit.scope?.model?.display_name, let used = limit.percent else { continue }
            let window = (limit.group ?? "").lowercased().contains("week") || (limit.group ?? "").contains("seven")
                ? "weekly" : (limit.group ?? "limit").replacingOccurrences(of: "_", with: " ")
            let label = "\(model) \(window)"
            guard !report.meters.contains(where: { $0.label.lowercased() == label.lowercased() }) else { continue }
            report.meters.append(UsageMeter(label: label, usedPercent: min(100, max(0, used)),
                                            resetsAt: limit.resets_at.flatMap(UsageStore.isoDate)))
        }
        if usage.extra_usage?.is_enabled == true, let used = usage.extra_usage?.utilization {
            report.details.append("Extra usage: \(UsageStore.percentText(used)) of the monthly limit")
        }
        report.limitReached = report.meters.contains { $0.usedPercent >= 100 && ($0.resetsAt ?? .distantFuture) > now }
        return report
    }

    // MARK: Cursor

    static let cursorKeychainService = "Cursor Safe Storage"
    static let cursorDefaultBackend = URL(string: "https://api2.cursor.sh")!

    static func cursor(token cached: String?, home: URL, now: Date) async throws -> Answer {
        let stored = cursorStored(home: home)
        let token: String
        if let cached { token = cached } else {
            guard let value = stored.token else { throw Failure.message("Cursor is not signed in on this Mac") }
            token = try cursorToken(value)
        }
        var request = URLRequest(url: stored.backend.appending(path: "aiserver.v1.DashboardService/GetCurrentPeriodUsage"))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let data = try await send(request, to: "Cursor", signIn: "Cursor’s sign-in")
        var report = try cursorReport(data)
        // Credit grants are not part of the period's usage. A second, optional request: if it fails
        // the usage still shows.
        var grants = request
        grants.url = stored.backend.appending(path: "aiserver.v1.DashboardService/GetUsageLimitStatusAndActiveGrants")
        if let answer = try? await send(grants, to: "Cursor", signIn: "Cursor’s sign-in") {
            report.credits = cursorCredits(answer, now: now)
        }
        report.plan = UsageStore.cursorPlan(home: home)
        report.readAt = now
        return Answer(report: report, token: token)
    }

    /// The sign-in and server address Cursor saves in its settings database.
    static func cursorStored(home: URL) -> (token: String?, backend: URL) {
        let url = home.appending(path: "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        guard FileManager.default.fileExists(atPath: url.path), let database = ReadOnlySQLite.open(url) else {
            return (nil, cursorDefaultBackend)
        }
        defer { sqlite3_close(database) }
        func value(_ key: String) -> String? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT value FROM ItemTable WHERE key = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK
            else { return nil }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: text).trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
        }
        // Only Cursor's own servers: anything else in that field is ignored.
        var backend = cursorDefaultBackend
        if let text = value("cursorAuth/storedServerBackendUrl"), let url = URL(string: text), url.scheme == "https",
           let host = url.host, host == "cursor.sh" || host.hasSuffix(".cursor.sh") || host == "cursor.com" || host.hasSuffix(".cursor.com") {
            backend = url
        }
        return (value("cursorAuth/accessToken").flatMap { $0.isEmpty ? nil : $0 }, backend)
    }

    static let cursorSafeStoragePrefix = "cursor-safe-storage:v1:"

    /// Cursor encrypts its sign-in the way Electron's safe storage does on a Mac: AES-128 in CBC mode with a
    /// key derived from a password it keeps in the Keychain. Reading that password is what macOS asks about.
    static func cursorToken(_ stored: String) throws -> String {
        guard stored.hasPrefix(cursorSafeStoragePrefix) else { return stored }
        let password = try keychainPassword(service: cursorKeychainService, app: "Cursor")
        guard let sealed = Data(base64Encoded: padded(String(stored.dropFirst(cursorSafeStoragePrefix.count)))),
              let token = safeStorageOpen(sealed, password: password)
        else { throw Failure.message("Side Eye could not read Cursor’s sign-in") }
        return token
    }

    private static func padded(_ base64: String) -> String {
        base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)
    }

    /// Opens a value sealed by Electron's safe storage ("v10", then AES-128-CBC).
    static func safeStorageOpen(_ sealed: Data, password: Data) -> String? {
        guard sealed.starts(with: Data("v10".utf8)), let key = safeStorageKey(password) else { return nil }
        let body = sealed.dropFirst(3)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: body.count + kCCBlockSizeAES128)
        var written = 0
        let outputCount = output.count
        let status = output.withUnsafeMutableBytes { out in
            body.withUnsafeBytes { input in
                iv.withUnsafeBytes { vector in
                    key.withUnsafeBytes { keyBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, vector.baseAddress,
                                input.baseAddress, body.count, out.baseAddress, outputCount, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return String(data: output.prefix(written), encoding: .utf8)
    }

    /// Seals `text` as Electron's safe storage does. Only the self-test uses it, with an invented password.
    static func safeStorageSeal(_ text: String, password: Data) -> Data? {
        guard let key = safeStorageKey(password) else { return nil }
        let input = Data(text.utf8)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: input.count + kCCBlockSizeAES128)
        var written = 0
        let outputCount = output.count
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { bytes in
                iv.withUnsafeBytes { vector in
                    key.withUnsafeBytes { keyBytes in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, vector.baseAddress,
                                bytes.baseAddress, input.count, out.baseAddress, outputCount, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data("v10".utf8) + output.prefix(written)
    }

    private static func safeStorageKey(_ password: Data) -> Data? {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let status = key.withUnsafeMutableBytes { keyBytes in
            password.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         keyBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), kCCKeySizeAES128)
                }
            }
        }
        return status == kCCSuccess ? key : nil
    }

    struct CursorUsage: Decodable {
        let billingCycleEnd: Flexible?
        let planUsage: PlanUsage?
        let spendLimitUsage: SpendLimit?
        /// Cursor's own one-line status, such as a note that a limit was hit.
        let displayMessage: String?

        struct PlanUsage: Decodable {
            /// Cents. The total is the included spend plus the free bonus Cursor adds beyond it.
            let totalSpend: Flexible?
            let includedSpend: Flexible?
            let bonusSpend: Flexible?
            let limit: Flexible?
            let autoPercentUsed: Flexible?
            let apiPercentUsed: Flexible?
            let totalPercentUsed: Flexible?
        }
        struct SpendLimit: Decodable {
            let individualLimit: Flexible?
            let individualUsed: Flexible?
            let pooledLimit: Flexible?
            let pooledUsed: Flexible?
        }
    }

    /// A number Connect's JSON may send as a number or, for 64-bit fields, as a string.
    struct Flexible: Decodable {
        let value: Double
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) {
                value = number
            } else if let text = try? container.decode(String.self), let number = Double(text) {
                value = number
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a number")
            }
        }
    }

    static func cursorReport(_ data: Data) throws -> UsageReport {
        guard let usage = try? JSONDecoder().decode(CursorUsage.self, from: data) else {
            throw Failure.message("Cursor’s answer was not in a form Side Eye knows")
        }
        var report = UsageReport(source: .cursor, canFetch: true)
        let resets = usage.billingCycleEnd.map { Date(timeIntervalSince1970: $0.value / 1000) }
        let plan = usage.planUsage
        let limit = plan?.limit?.value ?? 0
        let spent = plan?.includedSpend?.value ?? plan?.totalSpend?.value
        if let total = plan?.totalPercentUsed?.value ?? (limit > 0 ? spent.map { $0 / limit * 100 } : nil) {
            report.meters.append(UsageMeter(label: "Included usage", usedPercent: min(100, max(0, total)), resetsAt: resets))
        }
        if let auto = plan?.autoPercentUsed?.value {
            report.meters.append(UsageMeter(label: "Auto", usedPercent: min(100, max(0, auto)), resetsAt: resets))
        }
        if let api = plan?.apiPercentUsed?.value {
            report.meters.append(UsageMeter(label: "Other models", usedPercent: min(100, max(0, api)), resetsAt: resets))
        }
        if let bonus = plan?.bonusSpend?.value, bonus > 0, let included = plan?.includedSpend?.value {
            let total = plan?.totalSpend?.value ?? included + bonus
            report.details.append("\(dollars(total)) spent: \(dollars(included)) included, \(dollars(bonus)) free bonus")
        } else if limit > 0, let spent {
            report.details.append("\(dollars(spent)) of \(dollars(limit)) included spent")
        }
        if let message = usage.displayMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty, message.count <= 80 {
            report.details.append(message)
        }
        if let spend = usage.spendLimitUsage {
            if let cap = spend.individualLimit?.value, cap > 0 {
                report.details.append("On-demand: \(dollars(spend.individualUsed?.value ?? 0)) of \(dollars(cap))")
            } else if let cap = spend.pooledLimit?.value, cap > 0 {
                report.details.append("Team on-demand: \(dollars(spend.pooledUsed?.value ?? 0)) of \(dollars(cap))")
            }
        }
        return report
    }

    /// The credit grants a person or their team was given, such as a promotion: what is left of them
    /// all and when the first one runs out.
    static func cursorCredits(_ data: Data, now: Date) -> String? {
        struct Answer: Decodable {
            let activeGrants: [Grant]?
            struct Grant: Decodable {
                /// Cents.
                let remainingCents: Flexible?
                let totalCents: Flexible?
                let expiresAtMs: Flexible?
            }
        }
        guard let grants = (try? JSONDecoder().decode(Answer.self, from: data))?.activeGrants else { return nil }
        let total = grants.reduce(0) { $0 + ($1.totalCents?.value ?? 0) }
        guard total > 0 else { return nil }
        let left = grants.reduce(0) { $0 + ($1.remainingCents?.value ?? 0) }
        var text = "\(dollars(left)) of \(dollars(total)) credits left"
        if let first = grants.compactMap({ $0.expiresAtMs?.value }).filter({ $0 > 0 }).min() {
            text += ", expire \(UsageStore.timeText(Date(timeIntervalSince1970: first / 1000), now: now))"
        }
        return text
    }

    static func dollars(_ cents: Double) -> String {
        let money = NumberFormatter()
        money.numberStyle = .currency
        money.currencyCode = "USD"
        return money.string(from: NSNumber(value: cents / 100)) ?? String(format: "$%.2f", cents / 100)
    }

    // MARK: Antigravity

    static func antigravity(home: URL, now: Date) async throws -> Answer {
        guard let (port, csrf) = antigravityServer(home: home) else {
            throw Failure.message("Antigravity is not running, open it to see its quota")
        }
        func ask(_ method: String, _ body: String) async throws -> Data {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)")!)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            request.setValue(csrf, forHTTPHeaderField: "X-Codeium-Csrf-Token")
            return try await send(request, to: "Antigravity", signIn: "Antigravity’s local token")
        }
        // The plan and credits, and each model's quota; then the windows Antigravity's own quota panel shows,
        // from what Antigravity last heard from Google rather than a new request.
        let status = try await ask("GetUserStatus", #"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#)
        let summary = try? await ask("RetrieveUserQuotaSummary", #"{"forceRefresh":false}"#)
        var report = try antigravityReport(status: status, summary: summary)
        report.readAt = now
        return Answer(report: report, token: nil)
    }

    /// The port and local token of Antigravity's running server, from the file it writes for its window.
    /// Nil when no such server is running.
    static func antigravityServer(home: URL) -> (port: Int, csrf: String)? {
        let daemon = home.appending(path: AntigravityStore.folder).appending(path: "daemon")
        struct Hub: Decodable {
            let pid: Int32?
            let httpPort: Int?
            let csrfToken: String?
        }
        let files = ((try? FileManager.default.contentsOfDirectory(at: daemon, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted {
                let first = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let second = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return first > second
            }
        let hub = files.lazy.compactMap { url -> Hub? in
            guard let data = try? Data(contentsOf: url), data.count < 65_536,
                  let hub = try? JSONDecoder().decode(Hub.self, from: data), let pid = hub.pid, pid > 0,
                  kill(pid, 0) == 0 else { return nil }
            return hub
        }.first
        guard let hub, let port = hub.httpPort, (1...65_535).contains(port), let csrf = hub.csrfToken, !csrf.isEmpty
        else { return nil }
        return (port, csrf)
    }

    struct AntigravityStatus: Decodable {
        let userStatus: User?
        struct User: Decodable {
            let planStatus: PlanStatus?
            let cascadeModelConfigData: Models?
            let userTier: Tier?
        }
        struct PlanStatus: Decodable {
            let planInfo: PlanInfo?
        }
        struct PlanInfo: Decodable {
            let planName: String?
        }
        struct Tier: Decodable {
            let name: String?
            let availableCredits: [Credit]?
        }
        struct Credit: Decodable {
            let creditType: String?
            /// Proto3 JSON leaves out a zero.
            let creditAmount: Flexible?
        }
        struct Models: Decodable {
            let clientModelConfigs: [Model]?
        }
        struct Model: Decodable {
            let label: String?
            let quotaInfo: Quota?
        }
        struct Quota: Decodable {
            /// Proto3 JSON leaves out a zero, so a quota without it has nothing left.
            let remainingFraction: Double?
            let resetTime: String?
        }
    }

    struct AntigravitySummary: Decodable {
        let response: Response?
        struct Response: Decodable {
            let groups: [Group]?
        }
        struct Group: Decodable {
            let displayName: String?
            let buckets: [Bucket]?
        }
        struct Bucket: Decodable {
            let displayName: String?
            /// "5h", "weekly", "daily".
            let window: String?
            let remainingFraction: Double?
            let resetTime: String?
            let disabled: Bool?
        }
    }

    /// The windows of Antigravity's quota summary, each named by its group, such as "Gemini Models 5-hour".
    /// Without a summary, each model's own quota from the status, models sharing one quota on one line.
    static func antigravityReport(status: Data, summary: Data?) throws -> UsageReport {
        guard let decoded = try? JSONDecoder().decode(AntigravityStatus.self, from: status), let user = decoded.userStatus else {
            throw Failure.message("Antigravity’s answer was not in a form Side Eye knows")
        }
        var report = UsageReport(source: .antigravity, canFetch: true)
        report.plan = user.userTier?.name ?? user.planStatus?.planInfo?.planName
        if let credit = user.userTier?.availableCredits?.first(where: { $0.creditType == "GOOGLE_ONE_AI" }) {
            let number = NumberFormatter()
            number.numberStyle = .decimal
            number.maximumFractionDigits = 0
            let amount = credit.creditAmount?.value ?? 0
            report.credits = "\(number.string(from: NSNumber(value: amount)) ?? "\(Int(amount))") AI credits"
        }
        let groups = summary.flatMap { try? JSONDecoder().decode(AntigravitySummary.self, from: $0) }?.response?.groups ?? []
        for group in groups {
            // Shortest window first, as with the other apps.
            let buckets = (group.buckets ?? []).filter { $0.disabled != true }
                .sorted { windowMinutes($0.window) < windowMinutes($1.window) }
            for bucket in buckets {
                let minutes = windowMinutes(bucket.window)
                let window = minutes == .max ? (bucket.displayName ?? "Limit") : UsageStore.windowName(minutes: minutes)
                let label = [group.displayName, group.displayName == nil ? window : window.lowercased()].compactMap { $0 }
                    .joined(separator: " ")
                let used = (1 - min(1, max(0, bucket.remainingFraction ?? 0))) * 100
                report.meters.append(UsageMeter(label: label, usedPercent: used, resetsAt: bucket.resetTime.flatMap(UsageStore.isoDate)))
            }
        }
        if !report.meters.isEmpty { return report }
        // Models that draw on one quota, such as the effort levels of one model, share a line.
        var shared: [(names: [String], used: Double, resets: String?)] = []
        for model in user.cascadeModelConfigData?.clientModelConfigs ?? [] {
            guard let label = model.label, let quota = model.quotaInfo else { continue }
            let used = (1 - min(1, max(0, quota.remainingFraction ?? 0))) * 100
            let name = modelName(label)
            if let index = shared.firstIndex(where: { $0.used == used && $0.resets == quota.resetTime }) {
                if !shared[index].names.contains(name) { shared[index].names.append(name) }
            } else {
                shared.append(([name], used, quota.resetTime))
            }
        }
        for group in shared {
            report.meters.append(UsageMeter(label: groupLabel(group.names), usedPercent: group.used,
                                            resetsAt: group.resets.flatMap(UsageStore.isoDate)))
        }
        return report
    }

    /// "5h" is 300 minutes, "weekly" 10,080. Unknown windows sort last.
    static func windowMinutes(_ window: String?) -> Int {
        let text = (window ?? "").lowercased()
        switch text {
        case "daily": return 24 * 60
        case "weekly": return 7 * 24 * 60
        default:
            guard let unit = text.last, let amount = Int(text.dropLast()), amount > 0 else { return .max }
            switch unit {
            case "m": return amount
            case "h": return amount * 60
            case "d": return amount * 24 * 60
            default: return .max
            }
        }
    }

    /// A model's name without the effort level Antigravity adds in brackets, as in "Model A (High)".
    static func modelName(_ label: String) -> String {
        guard label.hasSuffix(")"), let open = label.lastIndex(of: "("), open > label.startIndex else { return label }
        return label[..<open].trimmingCharacters(in: .whitespaces)
    }

    /// "Model A, B" for models whose names start alike, as "Model A" and "Model B" do.
    static func groupLabel(_ names: [String]) -> String {
        var parts: [String] = []
        var previous: [Substring] = []
        for name in names {
            let words = name.split(separator: " ")
            var shared = 0
            while shared < min(words.count - 1, previous.count), words[shared] == previous[shared] { shared += 1 }
            parts.append(words[shared...].joined(separator: " "))
            previous = words
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Sending and the Keychain

    /// Sends `request` and returns the body of a 200 answer. Errors say what happened in plain words and
    /// never carry the request, which holds the token.
    static func send(_ request: URLRequest, to name: String, signIn: String) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                throw Failure.message("No internet connection")
            case .timedOut:
                throw Failure.message("\(name) did not answer in time")
            case .cannotConnectToHost, .cannotFindHost:
                throw Failure.message(name == "Antigravity" ? "Antigravity is not running, open it to see its quota"
                                                            : "Side Eye could not reach \(name)")
            default:
                throw Failure.message("Side Eye could not reach \(name)")
            }
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: return data
        case 401, 403: throw Failure.refused("\(name) refused \(signIn), open the app to renew it")
        case 429: throw Failure.wait("\(name) asked Side Eye to wait, it will try again later")
        default: throw Failure.message("\(name) answered with error \(code)")
        }
    }

    /// The password of a generic Keychain item, as `security find-generic-password -w` prints it. The
    /// output goes only into memory; the tool's own messages are not kept either.
    static func securityToolPassword(service: String, app: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service, "-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch {
            throw Failure.message("The Keychain could not give \(app)’s sign-in")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try securityToolResult(status: process.terminationStatus, output: data, app: app)
    }

    /// What `security find-generic-password -w` printed, as the item's password: the tool ends it with a
    /// line break. Exit status 44 means there is no such item.
    static func securityToolResult(status: Int32, output: Data, app: String) throws -> Data {
        switch status {
        case 0:
            var data = output
            while let last = data.last, last == 0x0A || last == 0x0D { data.removeLast() }
            guard !data.isEmpty else { throw Failure.message("\(app)’s Keychain item is empty") }
            return data
        case 44:
            throw Failure.message("\(app) is not signed in on this Mac")
        case 128, 51:
            throw Failure.message("Keychain access to \(app)’s sign-in was not allowed")
        default:
            throw Failure.message("The Keychain could not give \(app)’s sign-in (error \(status))")
        }
    }

    /// The password of a generic Keychain item. macOS shows its own prompt first, and this waits for it.
    static func keychainPassword(service: String, app: String) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw Failure.message("\(app)’s Keychain item is empty") }
            return data
        case errSecItemNotFound:
            throw Failure.message("\(app) is not signed in on this Mac")
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            throw Failure.message("Keychain access to \(app)’s sign-in was not allowed")
        default:
            throw Failure.message("The Keychain could not give \(app)’s sign-in (error \(status))")
        }
    }
}

/// What the Usage tab shows, kept current: the readings apps keep on this Mac and the latest fetched
/// ones. It asks only for apps whose fetch is switched on: when the tab opens and the last answer is
/// more than a minute old, when you press R, and every 15 minutes.
@MainActor
final class UsageCenter: ObservableObject {
    static let shared = UsageCenter()

    /// The least time between two asks when the tab opens. Antigravity answers from this Mac, at no
    /// cost to anyone, so it is asked again sooner.
    static func openInterval(_ source: Source) -> TimeInterval { source == .antigravity ? 10 : 60 }
    /// The least time between two asks when you press R.
    static let refreshInterval: TimeInterval = 10
    static let backgroundInterval: TimeInterval = 15 * 60
    /// After the server asks Side Eye to wait.
    static let backoff: TimeInterval = 15 * 60

    var defaults: UserDefaults? = .standard
    var home = FileManager.default.homeDirectoryForCurrentUser
    /// The apps, in order, with their latest readings.
    @Published private(set) var shown: [UsageReport] = []
    /// Apps Side Eye is asking right now.
    @Published private(set) var running: Set<Source> = []
    /// Invented readings for the fixture windows. While set, nothing is read from disk or fetched.
    var fixture: [UsageReport]? {
        didSet { if let fixture { shown = fixture } }
    }
    private var results: [Source: UsageReport] = [:]
    private var tokens: [Source: String] = [:]
    private var lastAttempt: [Source: Date] = [:]
    private var notBefore: [Source: Date] = [:]
    private var timer: Timer?

    func isOn(_ source: Source) -> Bool { UsageFetch.isOn(source, in: defaults) && source.isEnabled(in: defaults) }

    /// Switching a fetch on asks at once, so a Keychain prompt comes right after the switch. Switching it
    /// off forgets the token and the last answer.
    func setFetching(_ source: Source, _ on: Bool) {
        defaults?.set(on, forKey: UsageFetch.key(source))
        if on {
            refresh(source, force: true)
        } else {
            tokens[source] = nil
            results[source] = nil
            lastAttempt[source] = nil
            notBefore[source] = nil
        }
        scheduleTimer()
        republish()
    }

    func start() {
        scheduleTimer()
        for source in UsageFetch.sources where isOn(source) { refresh(source, force: false) }
    }

    /// The Usage tab opened: read again what the apps keep, and ask where the last answer is old.
    func open() {
        guard fixture == nil else { return }
        republish()
        for source in UsageFetch.sources where isOn(source) { refresh(source, force: false, within: Self.openInterval(source)) }
    }

    /// R in the Usage tab.
    func refreshNow() {
        guard fixture == nil else { return }
        republish()
        for source in UsageFetch.sources where isOn(source) { refresh(source, force: false, within: Self.refreshInterval) }
    }

    /// Whether Try again, beside a failed fetch's note, can ask now: not while Side Eye is asking, and not
    /// while the server has asked it to wait.
    func canRetry(_ source: Source, now: Date = Date()) -> Bool {
        fixture == nil && isOn(source) && !running.contains(source) && (notBefore[source].map { $0 <= now } ?? true)
    }

    /// Try again: asks at once. A refused or expired sign-in has left no token, so the app's sign-in is
    /// read afresh, and one the app has renewed since is picked up.
    func retry(_ source: Source) {
        guard canRetry(source) else { return }
        refresh(source, force: true)
    }

    func reports(now: Date = Date()) -> [UsageReport] {
        UsageStore.reports(home: home, defaults: defaults, now: now).map { local in
            guard local.canFetch else { return local }
            guard isOn(local.source) else {
                var offer = local
                offer.offersFetch = true
                return offer
            }
            var report = results[local.source] ?? UsageReport(source: local.source, plan: local.plan, canFetch: true)
            if running.contains(local.source) && results[local.source]?.hasReading != true {
                report.note = "Asking \(UsageFetch.destination(local.source))"
            }
            if report.plan == nil { report.plan = local.plan }
            return report
        }
    }

    /// Waits for every switched-on fetch, for `--diagnostics`.
    func refreshAll() async -> [UsageReport] {
        for source in UsageFetch.sources where isOn(source) { refresh(source, force: true) }
        while !running.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
        return reports()
    }

    private func republish() {
        guard fixture == nil else { return }
        let current = reports()
        if current != shown { shown = current }
    }

    private func refresh(_ source: Source, force: Bool, within interval: TimeInterval = 15 * 60) {
        let now = Date()
        guard isOn(source), !running.contains(source) else { return }
        if let wait = notBefore[source], wait > now { return }
        if !force, let last = lastAttempt[source], now.timeIntervalSince(last) < interval { return }
        running.insert(source)
        lastAttempt[source] = now
        republish()
        let token = tokens[source]
        let home = home
        Task.detached(priority: .utility) {
            var outcome: Result<UsageFetch.Answer, UsageFetch.Failure>
            do {
                outcome = .success(try await UsageFetch.fetch(source, token: token, home: home, now: Date()))
            } catch UsageFetch.Failure.refused(let text) where token != nil {
                // The app may have renewed its token since Side Eye read it: read it once more.
                do { outcome = .success(try await UsageFetch.fetch(source, token: nil, home: home, now: Date())) }
                catch let failure as UsageFetch.Failure { outcome = .failure(failure) }
                catch { outcome = .failure(.message(text)) }
            } catch let failure as UsageFetch.Failure {
                outcome = .failure(failure)
            } catch {
                outcome = .failure(.message("Side Eye could not fetch \(source.name)’s usage"))
            }
            await MainActor.run { [outcome] in UsageCenter.shared.finish(source, outcome) }
        }
    }

    private func finish(_ source: Source, _ outcome: Result<UsageFetch.Answer, UsageFetch.Failure>) {
        running.remove(source)
        // Switched off while it ran: keep nothing.
        guard isOn(source) else {
            republish()
            return
        }
        switch outcome {
        case .success(let answer):
            results[source] = answer.report
            tokens[source] = answer.token
        case .failure(let failure):
            if case .refused = failure { tokens[source] = nil }
            if case .wait = failure { notBefore[source] = Date().addingTimeInterval(Self.backoff) }
            // The last numbers stay, with the reason they are not newer.
            var report = results[source] ?? UsageReport(source: source, canFetch: true)
            report.note = failure.text
            results[source] = report
        }
        republish()
    }

    private func scheduleTimer() {
        let wanted = UsageFetch.sources.contains { isOn($0) }
        if !wanted {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.backgroundInterval, repeats: true) { _ in
            MainActor.assumeIsolated {
                for source in UsageFetch.sources { UsageCenter.shared.refresh(source, force: false) }
            }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
