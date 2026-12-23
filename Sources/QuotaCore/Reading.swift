import CryptoKit
import Foundation

package typealias Stamp = Int64

package extension Date {
    var stamp: Stamp { Stamp(timeIntervalSince1970) }
    init(stamp: Stamp) { self.init(timeIntervalSince1970: Double(stamp)) }
}

package enum WindowKind: Int, CaseIterable, Codable, Sendable, Identifiable {
    case fiveHours = 300, weekly = 10080

    package var id: Int { rawValue }
    package var seconds: Stamp { Stamp(rawValue) * 60 }
    package var label: String { self == .fiveHours ? "5 小时" : "每周" }
    package var short: String { self == .fiveHours ? "5H" : "W" }
}

package struct QuotaWindow: Equatable, Codable, Sendable {
    package let kind: WindowKind
    package let used: Int
    package let reset: Stamp?
    package var remaining: Int { 100 - used }
    package init(kind: WindowKind, used: Int, reset: Stamp?) {
        self.kind = kind
        self.used = used
        self.reset = reset
    }
}

package struct Reading: Sendable, Equatable {
    package let at: Stamp
    package let scope: String
    package let plan: String
    package let windows: [QuotaWindow]
    package let credits: Int?
    package let allowed: Bool?
    package let maskedAccount: String?

    package init(at: Stamp, scope: String, plan: String, windows: [QuotaWindow],
                 credits: Int? = nil, allowed: Bool? = nil, maskedAccount: String? = nil) {
        self.at = at
        self.scope = scope
        self.plan = plan
        self.windows = windows
        self.credits = credits
        self.allowed = allowed
        self.maskedAccount = maskedAccount
    }
}

package enum MonitorError: String, Error, LocalizedError, Sendable, Codable {
    case missingCLI, needsLogin, unsupported, timeout, transport, service, incompatible
    case network, overloaded, rateLimited, denied
    case invalidData, noWindows, expired, storage, newerDatabase, clock

    // Keep only fixed categories. Neither the raw error nor its URL is retained.
    static func rpc(code: Int?, message: String?) -> Self {
        switch code {
        case -32601, -32602: return .incompatible
        case 401: return .needsLogin
        case 403: return .denied
        case 429: return .rateLimited
        case -32001: return .overloaded
        case 408, 504: return .timeout
        default: break
        }
        let detail = message?.lowercased() ?? ""
        func status(_ number: Int) -> Bool {
            detail.range(of: #"(?:^|\b(?:status(?: code)?|http(?:/\d(?:\.\d)?)?|response)\s*[:=]?\s*)\#(number)\b"#,
                         options: .regularExpression) != nil
        }
        if detail.contains("too many requests") || detail.contains("rate limit exceeded")
            || status(429) { return .rateLimited }
        if detail.contains("unauthorized") || detail.contains("not logged in")
            || status(401) { return .needsLogin }
        if detail.contains("forbidden") || status(403) { return .denied }
        if detail.contains("server overloaded") { return .overloaded }
        if detail.contains("timed out") || detail.contains("timeout") { return .timeout }
        if detail.contains("error sending request") || detail.contains("connection reset")
            || detail.contains("connection refused") || detail.contains("dns error")
            || detail.contains("network is unreachable") { return .network }
        return .service
    }

    package var quickRetry: Bool {
        switch self {
        case .network, .timeout, .transport, .service, .expired: true
        default: false
        }
    }

    package var errorDescription: String? {
        switch self {
        case .missingCLI: "找不到 Codex。请安装 ChatGPT 桌面版或 Codex CLI。"
        case .needsLogin: "请在 ChatGPT 桌面版或 Codex 中登录，再点刷新。"
        case .unsupported: "当前登录方式不支持读取 ChatGPT 套餐额度。"
        case .timeout: "Codex 请求超时。"
        case .network: "额度请求发送失败。"
        case .overloaded: "Codex 服务繁忙。"
        case .rateLimited: "额度查询频率受限。"
        case .denied: "额度服务拒绝了本次访问。"
        case .transport: "本机 Codex 连接中断。"
        case .service: "Codex 暂未返回额度。"
        case .incompatible: "当前 Codex 版本不支持此接口，请更新后重试。"
        case .invalidData: "额度数据格式异常，已保留上次有效记录。"
        case .noWindows: "官方未提供可识别的 5 小时或每周窗口。"
        case .expired: "官方尚未提供新一期的有效数据，正在等待更新。"
        case .storage: "无法读写本地数据库，请检查磁盘空间和文件权限。"
        case .newerDatabase: "数据库由更新版本创建，请升级应用后打开。"
        case .clock: "本机时间早于最新记录，请检查系统时间。"
        }
    }
}

/// Decodes only the fields used by the UI or ledger. Never print raw RPCs.
package enum ResponseDecoder {
    private struct AccountResponse: Decodable {
        struct Account: Decodable {
            let type: String
            let email: String?
            let planType: String?
        }
        let account: Account?
        let userId: String?
    }
    private struct Bucket: Decodable {
        struct Slot: Decodable {
            let windowDurationMins: Int?
            let usedPercent: Int?
            let resetsAt: Stamp?
        }
        let limitId: String?
        let planType: String?
        let primary: Slot?
        let secondary: Slot?
    }
    private struct Limits: Decodable {
        struct Buckets: Decodable { let codex: Bucket? }
        struct Resets: Decodable { let availableCount: Int? }
        let accountId: String?
        let rateLimitsByLimitId: Buckets?
        let rateLimits: Bucket?
        let rateLimitResetCredits: Resets?
        let ordinaryUsageAllowed: Bool?
    }

    static func nonempty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    static func mask(_ email: String?) -> String? {
        guard let email else { return nil }
        let parts = email.split(separator: "@")
        guard parts.count == 2, let first = parts.first?.first else { return nil }
        return String(first) + "•••@" + parts[1].prefix(38)
    }

    package static func parse(account: Data?, limits: Data, at: Stamp) throws -> Reading {
        let decoder = JSONDecoder()
        guard let payload = try? decoder.decode(Limits.self, from: limits) else { throw MonitorError.invalidData }
        var response: AccountResponse?
        if let account {
            guard let decoded = try? decoder.decode(AccountResponse.self, from: account) else {
                throw MonitorError.invalidData
            }
            guard let details = decoded.account else { throw MonitorError.needsLogin }
            guard details.type == "chatgpt" else { throw MonitorError.unsupported }
            response = decoded
        }
        // A multi-bucket response must explicitly contain codex. Never mix in model aliases.
        let bucket: Bucket
        if let groups = payload.rateLimitsByLimitId {
            guard let matched = groups.codex, matched.limitId == nil || matched.limitId == "codex" else {
                throw MonitorError.noWindows
            }
            bucket = matched
        } else if let legacy = payload.rateLimits, legacy.limitId == "codex" || legacy.limitId == nil {
            bucket = legacy
        } else {
            throw MonitorError.noWindows
        }
        let candidates = [payload.accountId, response?.userId, response?.account?.email?.lowercased()]
        guard let key = candidates.compactMap(nonempty).first else {
            throw MonitorError.invalidData
        }
        let scope = SHA256.hash(data: Data(("quota-monitor/v1/" + key).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let plan = bucket.planType ?? response?.account?.planType ?? "unknown"
        var windows: [QuotaWindow] = []
        var stale = false
        for slot in [bucket.primary, bucket.secondary].compactMap({ $0 }) {
            guard let mins = slot.windowDurationMins, let kind = WindowKind(rawValue: mins) else { continue }
            guard let used = slot.usedPercent, (0...100).contains(used),
                  !windows.contains(where: { $0.kind == kind }) else { throw MonitorError.invalidData }
            if let reset = slot.resetsAt {
                // Already expired responses are not fresh readings. Reject millisecond timestamps.
                guard reset > at else { stale = true; continue }
                guard reset - at < 366 * 86400 else { throw MonitorError.invalidData }
            }
            windows.append(QuotaWindow(kind: kind, used: used, reset: slot.resetsAt))
        }
        guard !windows.isEmpty else { throw stale ? MonitorError.expired : MonitorError.noWindows }
        let credits = payload.rateLimitResetCredits?.availableCount
        guard credits ?? 0 >= 0 else { throw MonitorError.invalidData }
        return Reading(at: at, scope: scope, plan: plan, windows: windows, credits: credits,
                       allowed: payload.ordinaryUsageAllowed, maskedAccount: mask(response?.account?.email))
    }
}
