import Foundation

package enum EndReason: String, Codable, Sendable {
    case normal, early, unknown

    package var title: String {
        switch self {
        case .normal: "正常重置"
        case .early: "提前重置"
        case .unknown: "原因未知"
        }
    }
}

package enum Evidence: String, Codable, Sendable {
    case due, refreshed, creditChange, missing
    package var explanation: String {
        switch self {
        case .due: "已跨过有效期限，官方返回了新期限。"
        case .refreshed: "到期前用量明显回落且期限变更，复查后仍一致。无法区分自动重置和主动重置。"
        case .creditChange: "用量刷新伴随可用重置次数减少，可能使用了重置资格，也可能恰好过期。"
        case .missing: "采集间隔过长，期间可能发生多次重置，无法还原各期。"
        }
    }
}

package struct Quality: OptionSet, Codable, Sendable, Equatable {
    package let rawValue: Int
    package init(rawValue: Int) { self.rawValue = rawValue }
    package static let joined = Quality(rawValue: 1)
    package static let gap = Quality(rawValue: 2)
    package static let moved = Quality(rawValue: 4)
    package static let correction = Quality(rawValue: 8)
    package static let planChange = Quality(rawValue: 16)
    package static let possibleSkips = Quality(rawValue: 32)
    package static let lastMissing = Quality(rawValue: 64)
    package static let transient = Quality(rawValue: 128)
    package static let noDeadline = Quality(rawValue: 256)

    package var notes: [String] {
        let labels: [(Quality, String)] = [
            (.joined, "中途开始记录"), (.gap, "采集有间断"), (.moved, "期限有调整"),
            (.correction, "用量有修正"), (.planChange, "套餐变动"),
            (.possibleSkips, "可能漏过多次重置"), (.lastMissing, "缺少临近重置的样本"),
            (.transient, "曾过滤异常读数"), (.noDeadline, "曾缺少期限")
        ]
        return labels.compactMap { contains($0.0) ? $0.1 : nil }
    }

    package var summary: String {
        if contains(.possibleSkips) { return "可能漏期" }
        if contains(.lastMissing) || contains(.gap) { return "有缺口" }
        if contains(.joined) { return "中途接入" }
        if contains(.correction) || contains(.planChange) { return "有修正" }
        return "连续采集"
    }
}

package struct Observation: Codable, Sendable, Equatable {
    package let at: Stamp
    package let window: QuotaWindow
    package let plan: String
    package let credits: Int?
    package let cadence: Int

    package init(at: Stamp, window: QuotaWindow, plan: String, credits: Int?, cadence: Int) {
        self.at = at
        self.window = window
        self.plan = plan
        self.credits = credits
        self.cadence = cadence
    }
}

package struct Cycle: Identifiable, Equatable, Sendable {
    package var id: Int64
    package let kind: WindowKind
    /// The cycle started between startLower and firstAt. A nil lower bound means unknown.
    package let startLower: Stamp?
    package let firstAt: Stamp
    package let originalReset: Stamp?
    package var latest: Observation
    package var peak: Int
    package var count: Int
    package var quality: Quality
    /// If closed, the reset occurred between latest.at and endUpper.
    package var endUpper: Stamp?
    package var reason: EndReason?
    package var evidence: Evidence?
    package var pending: Observation?
    // Used for adjudication only. An omitted timestamp is still displayed as unavailable.
    var priorDeadline: Stamp?
    var referenceDeadline: Stamp? { deadline ?? priorDeadline }

    // The server may return now + five hours on every idle read. Keep these
    // observations, but do not count idle time as elapsed active quota time.
    struct Activation: Sendable, Equatable {
        let before: Stamp
        let at: Stamp
        let reset: Stamp?
    }
    package var waitingForUse = false
    var activation: Activation?
    package var beganAfterIdle: Bool { activation != nil }
    package var startEarliest: Stamp? { waitingForUse ? nil : activation?.before ?? startLower }
    package var activeFirst: Stamp { activation?.at ?? firstAt }
    package var initialDeadline: Stamp? { waitingForUse ? nil : activation?.reset ?? originalReset }
    package var used: Int { latest.window.used }
    package var remaining: Int { latest.window.remaining }
    package var deadline: Stamp? { latest.window.reset }
    package var lastAt: Stamp { latest.at }
    package var estimatedStart: Stamp? {
        if waitingForUse { return nil }
        if let activation {
            if let reset = activation.reset {
                let derived = reset - kind.seconds
                if (activation.before...activation.at).contains(derived) { return derived }
            }
            return activation.at
        }
        if startLower != nil { return firstAt }
        guard let reset = originalReset, reset - kind.seconds <= firstAt else { return nil }
        return reset - kind.seconds
    }
    package var minDuration: Stamp { waitingForUse ? 0 : lastAt - activeFirst }
    package var maxDuration: Stamp? {
        guard let startEarliest else { return nil }
        return (endUpper ?? lastAt) - startEarliest
    }

    package func fractionOfTimeLeft(at: Stamp) -> Double? {
        guard let start = estimatedStart, let reset = deadline, reset > start,
              !quality.contains(.possibleSkips) else { return nil }
        return min(1, max(0, Double(reset - at) / Double(reset - start)))
    }
}

struct Mutation: Sendable {
    let closed: Cycle?
    let current: Cycle
    let samples: [Observation]
}

/// A pure per-window state machine. Never depends on a wall-clock timer to close a cycle.
enum CycleEngine {
    static let confirmAfter: Stamp = 6

    static func apply(_ next: Observation, to previous: Cycle?) -> Mutation? {
        guard let previous else { return start([next], after: nil) }
        guard previous.reason == nil, previous.kind == next.window.kind,
              next.at > (previous.pending?.at ?? previous.lastAt) else { return nil }
        var active = previous
        if let candidate = active.pending {
            guard next.at - candidate.at >= confirmAfter else {
                return Mutation(closed: nil, current: active, samples: [])
            }
            active.pending = nil
            let confirmsDrop = next.window.used >= candidate.window.used && next.window.used < active.used
            let stableReset = similar(candidate.window.reset, next.window.reset)
            let stablePlan = candidate.plan == next.plan
            if confirmsDrop && stableReset && stablePlan && next.at - candidate.at < active.kind.seconds {
                if let evidence = earlyEvidence(candidate, after: active) {
                    return rotate(active, with: [candidate, next], reason: .early, evidence: evidence)
                }
                if next.at < (active.referenceDeadline ?? .max) {
                    active.quality.insert(.correction)
                    return append([candidate, next], to: active)
                }
            }
            // An unconfirmed candidate cannot replace the last known valid percentage.
            active.quality.insert(.transient)
        }

        if !active.waitingForUse, let due = active.referenceDeadline, next.at >= due {
            guard let newDeadline = next.window.reset, newDeadline > next.at else { return nil }
            let uncertain = next.at - active.lastAt >= active.kind.seconds
            return rotate(active, with: [next], reason: uncertain ? .unknown : .normal,
                          evidence: uncertain ? .missing : .due)
        }
        if next.window.used < active.used {
            // Defer all regressions. A separate read (also after a restart) must corroborate them.
            active.pending = next
            return Mutation(closed: nil, current: active, samples: [])
        }
        return append([next], to: active)
    }

    static func similar(_ a: Stamp?, _ b: Stamp?) -> Bool {
        switch (a, b) {
        case let (.some(x), .some(y)): abs(x - y) <= 60
        case (nil, nil): true
        default: false
        }
    }

    private static func earlyEvidence(_ new: Observation, after old: Cycle) -> Evidence? {
        guard let due = old.referenceDeadline, new.at < due, let fresh = new.window.reset,
              fresh > new.at, new.plan == old.latest.plan else { return nil }
        let drop = old.used - new.window.used
        let nearEmpty = new.window.used <= 5 || new.window.used * 4 <= old.used
        let creditFell: Bool
        if let a = old.latest.credits, let b = new.credits { creditFell = b < a }
        else { creditFell = false }
        // Neither an earned credit nor a shifted timestamp on its own is evidence of a refresh.
        let changed = !similar(fresh, due)
        guard drop > 0, (nearEmpty || drop >= 50), changed || (creditFell && nearEmpty) else { return nil }
        guard drop >= 3 || new.window.used == 0 else { return nil }
        // For sparse histories a new schedule may hide more than one reset.
        guard new.at - old.lastAt < old.kind.seconds else { return nil }
        return creditFell ? .creditChange : .refreshed
    }

    private static func gapTolerance(_ a: Observation, _ b: Observation) -> Stamp {
        Stamp(max(a.cadence, b.cadence)) * 3 / 2 + 5
    }

    private static func rotate(_ prior: Cycle, with observations: [Observation],
                               reason: EndReason, evidence: Evidence) -> Mutation {
        var old = prior
        let first = observations[0]
        old.endUpper = first.at
        old.reason = reason
        old.evidence = evidence
        old.pending = nil
        if first.at - prior.lastAt > gapTolerance(prior.latest, first) {
            old.quality.formUnion([.gap, .lastMissing])
        }
        if reason == .unknown { old.quality.insert(.possibleSkips) }
        return start(observations, after: old)
    }

    private static func start(_ samples: [Observation], after closed: Cycle?) -> Mutation {
        let first = samples[0]
        var quality: Quality = closed == nil ? .joined : []
        if closed?.quality.contains(.lastMissing) == true { quality.insert(.gap) }
        if closed?.reason == .unknown { quality.insert(.possibleSkips) }
        if first.window.reset == nil { quality.insert(.noDeadline) }
        let initial = Cycle(id: 0, kind: first.window.kind, startLower: closed?.lastAt,
                            firstAt: first.at, originalReset: first.window.reset, latest: first,
                            peak: first.window.used, count: 1, quality: quality)
        let active = append(Array(samples.dropFirst()), to: initial).current
        return Mutation(closed: closed, current: active, samples: samples)
    }

    private static func append(_ samples: [Observation], to current: Cycle) -> Mutation {
        var updated = current
        for sample in samples {
            if sample.at - updated.lastAt > gapTolerance(updated.latest, sample) { updated.quality.insert(.gap) }
            if !updated.waitingForUse, let old = updated.referenceDeadline, let current = sample.window.reset,
               !similar(old, current) { updated.quality.insert(.moved) }
            updated.priorDeadline = sample.window.reset == nil ? updated.referenceDeadline : nil
            if sample.window.reset == nil { updated.quality.insert(.noDeadline) }
            if sample.plan != updated.latest.plan { updated.quality.insert(.planChange) }
            updated.peak = max(updated.peak, sample.window.used)
            updated.latest = sample
            updated.count += 1
        }
        return Mutation(closed: nil, current: updated, samples: samples)
    }
}
