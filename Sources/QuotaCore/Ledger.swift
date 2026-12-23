import Foundation

package struct Dashboard: Sendable {
    package let scope: String
    package let at: Stamp
    package let plan: String
    package let credits: Int?
    package let allowed: Bool?
    package let available: Set<WindowKind>
    package let active: [WindowKind: Cycle]
    package let averages: [WindowKind: Double]

    package var checking: Bool { active.values.contains { $0.pending != nil } }
}

package struct Update: Sendable {
    package let dashboard: Dashboard
    package let closed: [Cycle]
    package let accepted: Set<WindowKind>
}

package struct Point: Sendable, Identifiable, Equatable {
    package let cycle: Int64
    package let at: Stamp
    package let used: Int
    package let reset: Stamp?
    package let cadence: Int
    package var id: Stamp { at }
    package init(cycle: Int64, at: Stamp, used: Int, reset: Stamp?, cadence: Int = 60) {
        self.cycle = cycle
        self.at = at
        self.used = used
        self.reset = reset
        self.cadence = cadence
    }
}

/// Use one instance per serial owner. SQLite also serializes writers across processes.
package final class Ledger {
    let db: Database

    package init(file: URL) throws {
        let manager = FileManager.default
        let folder = file.deletingLastPathComponent()
        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        db = try Database(url: file)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    package func record(_ reading: Reading, cadence: Int = 60) throws -> Update {
        guard reading.at > 0, !reading.scope.isEmpty, !reading.windows.isEmpty,
              Set(reading.windows.map(\.kind)).count == reading.windows.count,
              (1...86400).contains(cadence), reading.credits ?? 0 >= 0 else {
            throw MonitorError.invalidData
        }
        return try db.transaction {
            let key = Value.text(reading.scope)
            let last = try db.rows("SELECT synced FROM accounts WHERE scope=?", [key]) { $0.int(0) }.first
            if let last, last >= reading.at {
                guard last - reading.at < 300 else { throw MonitorError.clock }
                guard let existing = try dashboard(scope: reading.scope) else { throw MonitorError.storage }
                return Update(dashboard: existing, closed: [], accepted: [])
            }
            let mask = reading.windows.reduce(0) { $0 | ($1.kind == .fiveHours ? 1 : 2) }
            try db.execute("""
                INSERT INTO accounts(scope,synced,plan,credits,allowed,present) VALUES(?,?,?,?,?,?)
                ON CONFLICT(scope) DO UPDATE SET synced=excluded.synced, plan=excluded.plan,
                credits=excluded.credits, allowed=excluded.allowed, present=excluded.present
                """, [key,.int(reading.at),.text(reading.plan),.int(reading.credits),
                      .int(reading.allowed.map { $0 ? 1 : 0 }),.int(mask)])
            let active = try openCycles(scope: reading.scope)
            var closed: [Cycle] = []
            var accepted = Set<WindowKind>()
            var usable = mask
            for window in reading.windows {
                guard (0...100).contains(window.used) else { throw MonitorError.invalidData }
                if let due = window.reset, due <= reading.at { throw MonitorError.expired }
                let sample = Observation(at: reading.at, window: window, plan: reading.plan,
                                         credits: reading.credits, cadence: cadence)
                guard let change = CycleEngine.apply(sample, to: active[window.kind]) else {
                    usable &= ~(window.kind == .fiveHours ? 1 : 2)
                    continue
                }
                if let old = change.closed {
                    _ = try save(old, scope: reading.scope)
                    closed.append(old)
                }
                let id = try save(change.current, scope: reading.scope)
                for point in change.samples {
                    try db.execute("INSERT INTO samples(cycle,at,used,next_reset,cadence) VALUES(?,?,?,?,?)",
                                   [.int(id), .int(point.at), .int(point.window.used),
                                    .int(point.window.reset), .int(point.cadence)])
                    accepted.insert(window.kind)
                }
            }
            guard usable > 0 else { throw MonitorError.expired }
            if usable != mask {
                try db.execute("UPDATE accounts SET present=? WHERE scope=?", [.int(usable), key])
            }
            guard let current = try dashboard(scope: reading.scope) else { throw MonitorError.storage }
            return Update(dashboard: current, closed: closed, accepted: accepted)
        }
    }

    private static let columns = """
        id,minutes,start_lo,first_at,original_reset,last_at,next_reset,used,peak,samples,
        plan,credits,cadence,quality,end_hi,reason,evidence,pending
        """

    private func decode(_ row: SQLRow) throws -> Cycle {
        guard let kind = WindowKind(rawValue: Int(row.int(1))), let plan = row.text(10) else {
            throw MonitorError.storage
        }
        let latest = Observation(at: row.int(5), window: QuotaWindow(kind: kind, used: Int(row.int(7)),
                                reset: row.optionalInt(6)), plan: plan, credits: row.optionalInt(11).map(Int.init),
                                cadence: Int(row.int(12)))
        let pending = try row.text(17).map { try JSONDecoder().decode(Observation.self, from: Data($0.utf8)) }
        let reason = row.text(15).flatMap(EndReason.init(rawValue:))
        let evidence = row.text(16).flatMap(Evidence.init(rawValue:))
        if row.optionalInt(14) != nil && (reason == nil || evidence == nil) { throw MonitorError.storage }
        var priorDeadline: Stamp?
        if row.optionalInt(6) == nil && reason == nil {
            priorDeadline = try db.rows("""
                SELECT next_reset FROM samples WHERE cycle=? AND next_reset IS NOT NULL ORDER BY at DESC LIMIT 1
                """, [.int(row.int(0))]) { $0.int(0) }.first
        }
        var cycle = Cycle(id: row.int(0), kind: kind, startLower: row.optionalInt(2), firstAt: row.int(3),
                     originalReset: row.optionalInt(4), latest: latest, peak: Int(row.int(8)), count: Int(row.int(9)),
                     quality: Quality(rawValue: Int(row.int(13))), endUpper: row.optionalInt(14),
                     reason: reason, evidence: evidence, pending: pending, priorDeadline: priorDeadline)
        try resolveIdlePeriod(&cycle)
        return cycle
    }

    /// Derived from raw data on read, so old installations keep all their samples.
    private func resolveIdlePeriod(_ cycle: inout Cycle) throws {
        guard cycle.kind == .fiveHours, let original = cycle.originalReset,
              abs(original - cycle.firstAt - cycle.kind.seconds) <= 5,
              cycle.lastAt - cycle.firstAt >= 15 else { return }
        let readings = try db.rows("""
            SELECT at,used,next_reset FROM samples WHERE cycle=? AND (at=? OR at>=?) ORDER BY at LIMIT 2
            """, [.int(cycle.id), .int(cycle.firstAt), .int(cycle.firstAt + 15)]) {
                ($0.int(0), $0.int(1), $0.optionalInt(2))
            }
        guard readings.count == 2, readings.allSatisfy({ item in
            guard let reset = item.2 else { return false }
            return item.1 == 0 && abs(reset - item.0 - cycle.kind.seconds) <= 5
        }) else { return }
        if cycle.peak == 0, let due = cycle.deadline, abs(due - cycle.lastAt - cycle.kind.seconds) <= 5 {
            cycle.waitingForUse = true
            cycle.quality.remove(.moved)
            return
        }
        let first = try db.rows("""
            SELECT at,next_reset FROM samples WHERE cycle=? AND
            (used>0 OR (next_reset IS NOT NULL AND abs(next_reset-at-?)>5)) ORDER BY at LIMIT 1
            """, [.int(cycle.id),.int(cycle.kind.seconds)]) { ($0.int(0), $0.optionalInt(1)) }.first
        guard let first, first.0 >= readings[1].0 else { return }
        let previous = try db.rows("""
            SELECT at FROM samples WHERE cycle=? AND at<? ORDER BY at DESC LIMIT 1
            """, [.int(cycle.id),.int(first.0)]) { $0.int(0) }.first
        guard let previous else { return }
        cycle.activation = Cycle.Activation(before:previous, at:first.0, reset:first.1)
        if CycleEngine.similar(first.1,cycle.deadline) { cycle.quality.remove(.moved) }
    }

    private func save(_ cycle: Cycle, scope: String) throws -> Int64 {
        let pending = try cycle.pending.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let fields: [Value] = [
            .int(cycle.lastAt), .int(cycle.deadline), .int(cycle.used), .int(cycle.peak), .int(cycle.count),
            .text(cycle.latest.plan), .int(cycle.latest.credits), .int(cycle.latest.cadence),
            .int(cycle.quality.rawValue), .int(cycle.endUpper), .text(cycle.reason?.rawValue),
            .text(cycle.evidence?.rawValue), .text(pending)
        ]
        if cycle.id == 0 {
            try db.execute("""
                INSERT INTO cycles(scope,minutes,start_lo,first_at,original_reset,last_at,next_reset,used,peak,
                samples,plan,credits,cadence,quality,end_hi,reason,evidence,pending)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, [.text(scope), .int(cycle.kind.rawValue), .int(cycle.startLower), .int(cycle.firstAt),
                       .int(cycle.originalReset)] + fields)
            return db.insertedID
        }
        // A closed row is immutable even if a caller replays a stale decision.
        try db.execute("""
            UPDATE cycles SET last_at=?,next_reset=?,used=?,peak=?,samples=?,plan=?,credits=?,cadence=?,
            quality=?,end_hi=?,reason=?,evidence=?,pending=? WHERE id=? AND end_hi IS NULL AND scope=?
            """, fields + [.int(cycle.id), .text(scope)])
        guard db.changes == 1 else { throw MonitorError.storage }
        return cycle.id
    }

    private func openCycles(scope: String) throws -> [WindowKind: Cycle] {
        let list = try db.rows("SELECT \(Self.columns) FROM cycles WHERE scope=? AND end_hi IS NULL",
                               [.text(scope)], read: decode)
        return Dictionary(uniqueKeysWithValues: list.map { ($0.kind, $0) })
    }

    package func dashboard(scope: String? = nil) throws -> Dashboard? {
        let filter = scope == nil ? "ORDER BY synced DESC LIMIT 1" : "WHERE scope=?"
        let params: [Value] = scope.map { [.text($0)] } ?? []
        let sql = "SELECT scope,synced,plan,credits,allowed,present FROM accounts " + filter
        return try db.rows(sql, params) { row -> Dashboard in
            guard let key = row.text(0), let plan = row.text(2) else { throw MonitorError.storage }
            let averages = try db.rows("""
                SELECT minutes,CAST(SUM(used) AS INTEGER),COUNT(*) FROM cycles
                WHERE scope=? AND end_hi IS NOT NULL GROUP BY minutes
                """, [.text(key)]) { item -> (WindowKind, Double) in
                    guard let kind = WindowKind(rawValue: Int(item.int(0))) else { throw MonitorError.storage }
                    return (kind, Double(item.int(1)) / Double(item.int(2)))
                }
            let present = WindowKind.allCases.filter { row.int(5) & ($0 == .fiveHours ? 1 : 2) != 0 }
            return Dashboard(scope: key, at: row.int(1), plan: plan, credits: row.optionalInt(3).map(Int.init),
                             allowed: row.optionalInt(4).map { $0 != 0 }, available: Set(present),
                             active: try openCycles(scope: key), averages: Dictionary(uniqueKeysWithValues: averages))
        }.first
    }

    package func cycles(scope: String, kind: WindowKind? = nil, since: Stamp? = nil) throws -> [Cycle] {
        var sql = "SELECT \(Self.columns) FROM cycles WHERE scope=?"
        var params: [Value] = [.text(scope)]
        if let kind { sql += " AND minutes=?"; params.append(.int(kind.rawValue)) }
        if let since { sql += " AND (end_hi IS NULL OR end_hi >= ?)"; params.append(.int(since)) }
        sql += " ORDER BY first_at DESC,id DESC"
        return try db.rows(sql, params, read: decode)
    }

    package func points(scope: String, cycle: Int64, since: Stamp? = nil) throws -> [Point] {
        try db.rows("""
            SELECT s.at,s.used,s.next_reset,s.cadence FROM samples s JOIN cycles c ON s.cycle=c.id
            WHERE c.scope=? AND s.cycle=? AND s.at>=? ORDER BY s.at
            """, [.text(scope),.int(cycle),.int(since ?? 0)]) { row in
                Point(cycle: cycle, at: row.int(0), used: Int(row.int(1)),
                      reset: row.optionalInt(2), cadence: Int(row.int(3)))
            }
    }

    package func claimAlert(_ key: String, at: Stamp) throws -> Bool {
        try db.execute("INSERT OR IGNORE INTO alerts(key,sent) VALUES(?,?)", [.text(key),.int(at)])
        return db.changes == 1
    }

    package func releaseAlert(_ key: String) throws {
        try db.execute("DELETE FROM alerts WHERE key=?", [.text(key)])
    }
}
