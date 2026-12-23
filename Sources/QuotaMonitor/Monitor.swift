import AppKit
import Combine
import Foundation
import QuotaCore
import ServiceManagement
import UserNotifications
import UniformTypeIdentifiers

enum Page: String, CaseIterable, Identifiable {
    case overview = "概览", history = "历史周期", trend = "使用趋势", settings = "设置"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.50percent"
        case .history: "chart.bar"
        case .trend: "chart.xyaxis.line"
        case .settings: "gearshape"
        }
    }
}

struct Preferences: Codable, Equatable {
    var interval = 60
    var usedInMenu = false
    var notifications = false
    var warnShort = true
    var warnWeek = true
    var shortLimit = 20
    var weekLimit = 20
    var depleted = true
    var normalReset = false
    var earlyReset = true
    var offline = true
    var offlineMinutes = 15
    func threshold(_ kind: WindowKind) -> Int { kind == .weekly ? weekLimit : shortLimit }

    func wants(_ type: AlertType, kind: WindowKind?) -> Bool {
        guard notifications else { return false }
        switch type {
        case .low: return kind == .fiveHours ? warnShort : warnWeek
        case .empty: return depleted
        case .normal: return normalReset
        case .early: return earlyReset
        case .offline: return offline
        }
    }

    static func load() -> Preferences {
        guard let data = UserDefaults.standard.data(forKey:"preferences"),
              let decoded = try? JSONDecoder().decode(Preferences.self, from: data),
              [60,120,300,600,900].contains(decoded.interval) else { return Preferences() }
        return decoded
    }
}

actor Library {
    let file: URL
    private var connection: Ledger?
    init(file: URL) { self.file = file }
    private func ledger() throws -> Ledger {
        if let connection { return connection }
        let store = try Ledger(file:file)
        connection = store
        return store
    }
    func last() throws -> Dashboard? { try ledger().dashboard() }
    func save(_ sample: Reading, cadence: Int) throws -> Update { try ledger().record(sample, cadence:cadence) }
    func cycles(_ scope: String, kind: WindowKind) throws -> [Cycle] { try ledger().cycles(scope:scope,kind:kind) }
    func points(_ scope: String, id: Int64) throws -> [Point] { try ledger().points(scope:scope,cycle:id) }
    func claim(_ alert: Alert) throws -> Bool { try ledger().claimAlert(alert.key, at:Date().stamp) }
    func release(_ alert: Alert) { try? ledger().releaseAlert(alert.key) }
    func export(_ type: ExportKind, scope: String, to file: URL) throws {
        try ledger().export(type,scope:scope,to:file)
    }
}

@MainActor
final class Monitor: ObservableObject {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Quota Monitor", isDirectory: true)
    static let file = directory.appendingPathComponent("Quota.sqlite")
    static let usagePage = URL(string: "https://chatgpt.com/settings/usage?tab=overview")!

    let library: Library
    @Published private(set) var data: Dashboard?
    @Published private(set) var maskedAccount: String?
    @Published private(set) var incident: SyncIncident? {
        didSet {
            guard let incident, let encoded = try? JSONEncoder().encode(incident) else { return }
            UserDefaults.standard.set(encoded, forKey: "lastSyncIncident")
        }
    }
    var issue: MonitorError? { incident?.pending == true ? incident?.reason : nil }
    @Published private(set) var busy = false
    @Published private(set) var nextSync: Stamp?
    @Published private(set) var fresh = false
    @Published var page = Page.overview
    @Published var kind = WindowKind.weekly
    @Published var filter = TimeFilter.month
    @Published var prefs: Preferences {
        didSet {
            if let encoded = try? JSONEncoder().encode(prefs) {
                UserDefaults.standard.set(encoded, forKey:"preferences")
            }
            if prefs.interval != oldValue.interval, !busy { schedule() }
            if prefs.usedInMenu != oldValue.usedInMenu { didChangeTitle?() }
        }
    }
    @Published var loginStatus: SMAppService.Status = .notRegistered
    @Published var noticesDenied = false
    @Published var settingsMessage: String?
    @Published var exporting = false

    var didChangeTitle: (() -> Void)?
    var openPage: ((Page) -> Void)?
    var openMenu: (() -> Void)?
    var quit: (() -> Void)?
    private var scheduled: Task<Void,Never>?
    private var nextProfileCheck: Stamp = 0
    private var offline = false
    // 1.0.1 knew only the start time. Preserve its alert key without inventing a cause or count.
    private var legacyOutage: Stamp?

    init(file: URL = Monitor.file) {
        library = Library(file:file)
        prefs = .load()
        let defaults = UserDefaults.standard
        if let saved = defaults.data(forKey: "lastSyncIncident") {
            incident = try? JSONDecoder().decode(SyncIncident.self, from: saved)
        }
        legacyOutage = (defaults.object(forKey: "firstFailedRead") as? NSNumber)?.int64Value
    }

    var plan: String {
        guard let plan = data?.plan, plan != "unknown" else { return "ChatGPT" }
        return "ChatGPT " + plan.replacingOccurrences(of: "_", with: " ").capitalized
    }
    var connectionLabel: String {
        if busy { return issue == nil ? "同步中" : "正在重试" }
        if retrying { return "等待重试" }
        if issue != nil { return "同步中断" }
        if !fresh { return "正在连接" }
        if data?.checking == true { return "复查中" }
        if data?.available.count == 1 { return "部分可用" }
        return "已连接"
    }
    private var retrying: Bool {
        incident?.isRetrying(lastSample: data?.at, now: Date().stamp, interval: prefs.interval) == true
    }
    var syncNotice: String? {
        guard let issue else { return nil }
        let when = nextSync.map { "将在 \(Display.time($0, second:true)) 重试。" } ?? ""
        return issue.localizedDescription + when
    }
    var menuTitle: String {
        let parts = WindowKind.allCases.map { kind in
            guard let data, data.available.contains(kind), let cycle = data.active[kind],
                  (cycle.deadline ?? .max) > Date().stamp else { return kind.short + " —" }
            let number = prefs.usedInMenu ? cycle.used : cycle.remaining
            return "\(kind.short) \(number)%"
        }
        return parts.joined(separator: " | ") + (issue == nil ? "" : retrying ? " …" : " !")
    }

    func start() {
        Task {
            do { data = try await library.last() }
            catch { incident = SyncIncident(since: Date().stamp, reason: error as? MonitorError ?? .storage) }
            didChangeTitle?()
            refresh()
        }
    }

    func updateNetwork(offline: Bool) {
        let reconnected = self.offline && !offline
        self.offline = offline
        if reconnected { refresh() }
    }

    func refresh() {
        guard !busy else { return }
        let previous = nextSync
        scheduled?.cancel()
        nextSync = nil
        busy = true
        didChangeTitle?()
        Task {
            let began = Date().stamp
            let skipProfile = began < nextProfileCheck ? data?.scope : nil
            do {
                let retrySend = !offline && (issue == nil || (issue == .network && (incident?.failures ?? 0) < 3))
                for try await event in CodexClient().events(skippingProfileFor: skipProfile, retrySend: retrySend) {
                    switch event {
                    case .reading(let reading):
                        let update = try await library.save(reading, cadence:prefs.interval)
                        if reading.scope != data?.scope { maskedAccount = nil }
                        if let email = reading.maskedAccount { maskedAccount = email }
                        if reading.scope != skipProfile { nextProfileCheck = reading.at + 900 }
                        data = update.dashboard
                        fresh = true
                        let anchor = PollPolicy.cadenceStart(began: began, now: reading.at,
                                                             interval: prefs.interval, incident: incident)
                        if incident?.pending == true { incident?.resolve(at: reading.at) }
                        if legacyOutage != nil {
                            legacyOutage = nil
                            UserDefaults.standard.removeObject(forKey: "firstFailedRead")
                        }
                        finishRefresh(started: anchor)
                        if prefs.notifications { await notify(update) }
                    case .profile(let scope, let email):
                        // A delayed label belongs only to the account that supplied the quotas.
                        if scope == data?.scope { maskedAccount = email }
                    }
                }
            } catch {
                fresh = false
                let failure = SyncIncident(since: began, reason: error as? MonitorError ?? .storage, previous: incident)
                incident = failure
                if let alert = Alert.offline(since:legacyOutage ?? failure.began,at:Date().stamp,minutes:prefs.offlineMinutes) {
                    await send(alert)
                }
                finishRefresh(started: began, previous: previous)
            }
        }
    }

    private func finishRefresh(started: Stamp, previous: Stamp? = nil) {
        busy = false
        didChangeTitle?()
        schedule(started:started, previous:previous)
    }

    private func schedule(started: Stamp? = nil, previous: Stamp? = nil) {
        scheduled?.cancel()
        let checking = data?.checking == true
        let failures = issue == nil ? 0 : (incident?.failures ?? 0)
        var delay = PollPolicy.delay(interval:prefs.interval, failures:failures, checking:checking,
                                     issue:issue, offline:offline)
        let now = Date().stamp
        if let issue, let started, !offline {
            delay = PollPolicy.preserveRetry(delay:delay, previous:previous, began:started, now:now, issue:issue)
        }
        if failures == 0, !checking {
            delay = max(5, delay - Int(max(0,now - (started ?? now))))
            if let nearest = data?.active.values.compactMap(\.deadline).filter({ $0 > now }).min() {
                delay = min(delay, Int(nearest - now) + 2)
            }
        }
        if failures > 0, prefs.notifications, prefs.offline, let since = legacyOutage ?? incident?.began {
            let remaining = Int(since - now) + prefs.offlineMinutes * 60
            if remaining > 0 { delay = min(delay, remaining) }
        }
        nextSync = now + Stamp(delay)
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(delay),tolerance:.seconds(1)) }
            catch { return }
            self?.refresh()
        }
    }

    private func notify(_ update: Update) async {
        let active = update.accepted.compactMap { update.dashboard.active[$0] }
        for cycle in update.closed + active {
            if let alert = Alert.forCycle(cycle,threshold:prefs.threshold(cycle.kind)) {
                await send(alert,kind:cycle.kind)
            }
        }
    }

    private func send(_ alert: Alert, kind: WindowKind? = nil) async {
        guard prefs.wants(alert.type,kind:kind), !noticesDenied else { return }
        guard (try? await library.claim(alert)) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.threadIdentifier = "quota-monitor"
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier:alert.key,content:content,trigger:nil))
        } catch {
            await library.release(alert)
            await checkPermission()
        }
    }

    func checkPermission() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        noticesDenied = status == .denied
    }

    func enableNotices(_ enabled: Bool) {
        guard enabled else { prefs.notifications = false; return }
        Task {
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert])
                prefs.notifications = granted
                noticesDenied = !granted
            } catch { settingsMessage = "无法请求通知权限，请到系统设置检查。" }
        }
    }

    func setLogin(_ enabled: Bool) {
        settingsMessage = nil
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch { settingsMessage = "未能更改登录项。请将应用放在「应用程序」中，并检查系统设置。" }
            loginStatus = SMAppService.mainApp.status
        }
    }

    func export(_ type: ExportKind) {
        guard let scope = data?.scope, !exporting else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Quota Monitor - " + type.label + ".csv"
        panel.canCreateDirectories = true
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try await library.export(type,scope:scope,to:file)
                settingsMessage = "已导出「" + file.lastPathComponent + "」。"
            } catch { settingsMessage = "导出未完成，请检查保存位置。" }
        }
    }
}
