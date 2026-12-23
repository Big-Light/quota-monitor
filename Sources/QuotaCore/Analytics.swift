import Foundation

package enum TimeFilter: Int, CaseIterable, Identifiable, Sendable {
    case week = 7, month = 30, quarter = 90, all = 0
    package var id: Int { rawValue }
    package var title: String { self == .all ? "全部" : "\(rawValue) 天" }
    package func since(_ now: Stamp) -> Stamp? { self == .all ? nil : now - Stamp(rawValue) * 86400 }
}

package struct Statistics: Sendable {
    package let completed: Int
    package let normal: Int
    package let early: Int
    package let unknown: Int
    package let exhausted: Int
    package let average: Double?
    package let high: Int?
    package let low: Int?
    package let incomplete: Int

    package init(_ cycles: [Cycle], kind: WindowKind, since: Stamp? = nil) {
        let eligible = cycles.filter { item in
            guard item.kind == kind, let end = item.endUpper else { return false }
            return end >= (since ?? 0)
        }
        completed = eligible.count
        normal = eligible.filter { $0.reason == .normal }.count
        early = eligible.filter { $0.reason == .early }.count
        unknown = eligible.filter { $0.reason == .unknown }.count
        exhausted = eligible.filter { $0.peak >= 100 }.count
        incomplete = eligible.filter { !$0.quality.intersection([.gap,.joined,.possibleSkips,.lastMissing]).isEmpty }.count
        let values = eligible.map(\.used)
        average = values.isEmpty ? nil : Double(values.reduce(0,+)) / Double(values.count)
        high = values.max()
        low = values.min()
    }
}

package enum Analytics {
    /// Conservative pace check. Ignore gaps, old data, oscillation and short bursts.
    package static func exhaustion(points: [Point], cycle: Cycle, now: Stamp) -> Stamp? {
        guard cycle.reason == nil, cycle.pending == nil, cycle.used < 100,
              let deadline = cycle.deadline, deadline > now,
              now - cycle.lastAt <= Stamp(max(180, cycle.latest.cadence * 2)) else { return nil }
        let minSpan: Stamp = cycle.kind == .weekly ? 21600 : 1800
        let lookback: Stamp = cycle.kind == .weekly ? 2 * 86400 : 7200
        let recent = points.filter { $0.cycle == cycle.id && $0.at >= now - lookback }
        guard recent.count >= 8, let start = recent.first, let end = recent.last,
              end.at == cycle.lastAt, end.at - start.at >= minSpan,
              end.used - start.used >= 5 else { return nil }
        var increases = 0
        for (a,b) in zip(recent, recent.dropFirst()) {
            guard b.at > a.at, b.at - a.at <= Stamp(max(a.cadence,b.cadence)) * 3 / 2 + 5,
                  b.used >= a.used, CycleEngine.similar(a.reset,b.reset) else { return nil }
            if b.used > a.used { increases += 1 }
        }
        let middle = recent[recent.count / 2]
        guard increases >= 4, end.used > middle.used, middle.used > start.used else { return nil }
        let overall = Double(end.used - start.used) / Double(end.at - start.at)
        let latest = Double(end.used - middle.used) / Double(end.at - middle.at)
        guard latest / overall >= 0.4, latest / overall <= 2.5 else { return nil }
        let estimate = end.at + Stamp(Double(100 - end.used) / max(overall, latest))
        return (estimate > now && estimate < deadline) ? estimate : nil
    }

    /// Preserve the step immediately before and after each change, including offline gaps.
    package static func compact(_ points: [Point]) -> [Point] {
        guard points.count > 2 else { return points }
        var result = [points[0]]
        for index in 1..<(points.count - 1) {
            let a = points[index - 1], b = points[index], c = points[index + 1]
            if a.used != b.used || b.used != c.used || !CycleEngine.similar(a.reset,b.reset) || !CycleEngine.similar(b.reset,c.reset)
                || discontinuous(a,b) || discontinuous(b,c) {
                result.append(b)
            }
        }
        result.append(points[points.count - 1])
        return result
    }

    package static func discontinuous(_ a: Point, _ b: Point) -> Bool {
        a.cycle != b.cycle || b.at - a.at > Stamp(max(a.cadence,b.cadence)) * 3 / 2 + 5
    }
}

/// Only the latest interruption is kept. Never persist an RPC message or an account identifier.
package struct SyncIncident: Codable, Equatable, Sendable {
    package let began: Stamp
    package private(set) var reason: MonitorError
    package private(set) var failures: Int
    package private(set) var recovered: Stamp?

    package init(since: Stamp, reason: MonitorError, previous: SyncIncident? = nil) {
        if let previous, previous.recovered == nil, previous.began <= since {
            began = previous.began
            failures = min(previous.failures, 9998) + 1
        } else {
            began = since
            failures = 1
        }
        self.reason = reason
    }

    package var pending: Bool { recovered == nil }

    package mutating func resolve(at time: Stamp) {
        if pending { recovered = max(began, time) }
    }

    package func isRetrying(lastSample: Stamp?, now: Stamp, interval: Int) -> Bool {
        guard pending, reason.quickRetry, failures <= 2, let lastSample else { return false }
        return now >= began && now - began < 60 && now - lastSample < Stamp(interval + 60)
    }
}

package enum PollPolicy {
    package static func delay(interval: Int, failures: Int, checking: Bool = false,
                              issue: MonitorError? = nil, offline: Bool = false) -> Int {
        if failures > 0 {
            if !offline, issue?.quickRetry == true {
                // Two near-term attempts can still land inside a normal one-minute cycle.
                if failures == 1 { return 4 }
                if failures == 2 { return 15 }
                // A local proxy may lose its upstream while NWPath remains satisfied.
                // Keep checking at the normal cadence so recovery is detected promptly.
                let limit = issue == .network || issue == .timeout ? max(60, interval) : 1800
                return min(limit, 45 * (1 << min(6, failures - 3)))
            }
            if issue == .overloaded {
                let base = 15 * (1 << min(7, failures - 1))
                return min(1800, base + Int.random(in: 0...base / 5))
            }
            return min(1800, max(60, interval) * (1 << min(5,failures)))
        }
        if checking { return Int(CycleEngine.confirmAfter) + 1 }
        return interval
    }

    package static func preserveRetry(delay: Int, previous: Stamp?, began: Stamp, now: Stamp,
                                      issue: MonitorError) -> Int {
        guard issue.quickRetry, let previous, previous > began else { return delay }
        return min(delay, max(1, Int(previous - now)))
    }

    package static func cadenceStart(began: Stamp, now: Stamp, interval: Int, incident: SyncIncident?) -> Stamp {
        guard let incident, incident.pending, incident.reason.quickRetry, incident.failures <= 2,
              incident.began <= began, now - incident.began <= Stamp(interval - 10) else { return began }
        return incident.began
    }
}

package enum AlertType: String, Sendable { case low, empty, normal, early, offline }

package struct Alert: Equatable, Sendable {
    package let key: String
    package let type: AlertType
    package let title: String
    package let body: String

    package static func forCycle(_ cycle: Cycle, threshold: Int) -> Alert? {
        let title = cycle.kind.label + "额度"
        let key = String(cycle.id) + "."
        if let reason = cycle.reason {
            guard reason != .unknown else { return nil }
            let early = reason == .early
            return Alert(key: key + "reset", type: early ? .early : .normal,
                         title: title + (early ? "可能已提前重置" : "已到期重置"),
                         body: "上期最后一次记录已用 \(cycle.used)%，未用 \(cycle.remaining)%。")
        }
        guard cycle.pending == nil else { return nil }
        if cycle.remaining == 0 {
            return Alert(key: key + "empty", type: .empty, title: title + "已耗尽",
                         body: "官方窗口显示已使用 100%。可在用量页查看账户状态。")
        }
        guard cycle.remaining < threshold else { return nil }
        return Alert(key: key + "low", type: .low, title: title + "不足",
                     body: "本期剩余 \(cycle.remaining)%，已低于 \(threshold)% 提醒线。")
    }

    package static func offline(since: Stamp, at: Stamp, minutes: Int) -> Alert? {
        guard at - since >= Stamp(minutes * 60) else { return nil }
        return Alert(key: "offline.\(since)", type: .offline, title: "额度同步中断",
                     body: "已连续 \(minutes) 分钟未能更新。请检查网络和 Codex 登录状态。")
    }
}
