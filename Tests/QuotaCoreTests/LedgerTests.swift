import Foundation
import XCTest
@testable import QuotaCore

final class LedgerTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var file: URL { root.appendingPathComponent("test.sqlite") }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func window(_ used: Int, _ reset: Stamp?, _ kind: WindowKind = .weekly) -> QuotaWindow {
        QuotaWindow(kind: kind, used: used, reset: reset)
    }

    func sample(_ time: Stamp, _ used: Int, _ reset: Stamp?, credits: Int? = nil,
                plan: String = "plus", scope: String = "account-A", short: QuotaWindow? = nil) -> Reading {
        Reading(at: time, scope: scope, plan: plan, windows: [window(used,reset),short].compactMap { $0 }, credits: credits)
    }

    func testWeeklyEarlyResetDoesNotTouchShortAndRetains78Percent() throws {
        // Dec 11–18. Dec 14 final pre-reset sample 78%. The next reset is deliberately not a week away.
        let start: Stamp = 1_797_004_800, due = start + 7 * 86400
        let now = start + 3 * 86400, revised = now + 4 * 86400 + 9000
        let store = try Ledger(file: file)
        _ = try store.record(sample(start, 0, due))
        _ = try store.record(sample(now - 60, 78, due, credits: 2, short: window(51,now+3600,.fiveHours)))
        let check = try store.record(sample(now, 0, revised, credits: 1, short: window(52,now+3600,.fiveHours)))
        XCTAssertTrue(check.dashboard.checking)
        XCTAssertEqual(check.dashboard.active[.weekly]?.used, 78)
        XCTAssertEqual(check.dashboard.active[.fiveHours]?.used, 52)
        let openedAgain = try Ledger(file: file)
        let confirmed = try openedAgain.record(sample(now + 9, 1, revised, credits: 1, short: window(52,now+3600,.fiveHours)))
        let past = try XCTUnwrap(confirmed.closed.first)
        XCTAssertEqual(past.used, 78)
        XCTAssertEqual(past.remaining, 22)
        XCTAssertEqual(past.originalReset, due)
        XCTAssertEqual(past.endUpper, now)
        XCTAssertEqual(past.lastAt, now - 60)
        XCTAssertEqual(past.reason, .early)
        XCTAssertEqual(past.evidence, .creditChange)
        XCTAssertEqual(past.count, 2)
        XCTAssertNil(past.pending)
        let current = try XCTUnwrap(confirmed.dashboard.active[.weekly])
        XCTAssertEqual(current.firstAt, now)
        XCTAssertEqual(current.startLower, now - 60)
        XCTAssertEqual(current.originalReset, revised)
        XCTAssertEqual(current.count, 2)
        XCTAssertNotEqual(current.id, past.id)
        XCTAssertEqual(confirmed.dashboard.averages[.weekly], 78)
        XCTAssertEqual(confirmed.dashboard.active[.fiveHours]?.count, 3)
        XCTAssertEqual(try store.points(scope:"account-A",cycle:current.id).map(\.used),[0,1])
        XCTAssertEqual(try store.points(scope:"account-A",cycle:past.id).map(\.used),[0,78])
        _ = try store.record(sample(now + 100, 12, revised))
        XCTAssertEqual(try store.cycles(scope:"account-A",kind:.weekly).last, past)
    }

    func testAutomaticEarlyAndNormalAreIndependent() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(1000,81,30000,short:window(88,1050,.fiveHours)))
        let first = try store.record(sample(1060,0,41000,short:window(3,19100,.fiveHours)))
        XCTAssertEqual(first.closed.map(\.reason), [.normal])
        XCTAssertEqual(first.closed.first?.kind,.fiveHours)
        let next = try store.record(sample(1067,0,41000,short:window(3,19100,.fiveHours)))
        XCTAssertEqual(next.closed.map(\.reason), [.early])
        XCTAssertEqual(next.closed.first?.evidence,.refreshed)
        XCTAssertEqual(next.dashboard.averages[.fiveHours],88)
        XCTAssertEqual(next.dashboard.averages[.weekly],81)
    }

    func testDeadlineChangeCreditAwardOrExpiryDoNotReset() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(1,20,100,credits:0))
        _ = try store.record(sample(60,20,100,credits:2))
        _ = try store.record(sample(85,20,500,credits:1))
        let next = try store.record(sample(150,25,500,credits:0))
        XCTAssertTrue(next.closed.isEmpty)
        let active = try XCTUnwrap(next.dashboard.active[.weekly])
        XCTAssertEqual(active.originalReset,100)
        XCTAssertEqual(active.deadline,500)
        XCTAssertTrue(active.quality.contains(.moved))
        XCTAssertEqual(active.count,4)
    }

    func testShortLivedRollbackExcludedAndDuplicateCannotConfirm() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(100,64,3000))
        _ = try store.record(sample(160,0,4000))
        _ = try store.record(sample(160,0,4000))
        let next = try store.record(sample(220,65,3000))
        let active = try XCTUnwrap(next.dashboard.active[.weekly])
        XCTAssertEqual(active.used,65)
        XCTAssertTrue(active.quality.contains(.transient))
        XCTAssertEqual(active.count,2)
        XCTAssertEqual(try store.points(scope:"account-A",cycle:active.id).map(\.at),[100,220])
        XCTAssertTrue(next.closed.isEmpty)
    }

    func testSustainedDropWithSameDeadlineIsAdjustment() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(100,89,3000))
        _ = try store.record(sample(160,0,3000))
        let result = try store.record(sample(180,1,3000))
        XCTAssertTrue(result.closed.isEmpty)
        XCTAssertEqual(result.dashboard.active[.weekly]?.used,1)
        XCTAssertTrue(result.dashboard.active[.weekly]!.quality.contains(.correction))
    }

    func testChangedPlanDoesNotLookLikeEarlyReset() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(100,89,3000))
        _ = try store.record(sample(160,0,10000,plan:"pro"))
        let result = try store.record(sample(180,1,10000,plan:"pro"))
        XCTAssertTrue(result.closed.isEmpty)
        XCTAssertTrue(result.dashboard.active[.weekly]!.quality.contains(.planChange))
    }

    func testExpiredResponseRollsBackBothWindows() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(1000,65,2000,short:window(90,1010,.fiveHours)))
        XCTAssertThrowsError(try store.record(sample(1020,70,2000,short:window(0,1010,.fiveHours))))
        let live = try XCTUnwrap(store.dashboard())
        XCTAssertEqual(live.at,1000)
        XCTAssertEqual(live.active[.weekly]?.used,65)
        XCTAssertEqual(live.active[.weekly]?.count,1)
        XCTAssertThrowsError(try store.record(sample(1040,101,2000)))
        XCTAssertEqual(try store.cycles(scope:"account-A").count,2)
    }

    func testRestartAfterSleepPreservesEstimateAndDoesNotInventCycles() throws {
        let store = try Ledger(file: file)
        _ = try store.record(sample(1000,91,2000))
        let reopened = try Ledger(file: file)
        let normal = try reopened.record(sample(6400,95,500000))
        let previous = try XCTUnwrap(normal.closed.first)
        XCTAssertTrue(previous.quality.contains([.gap,.lastMissing,.joined]))
        XCTAssertEqual(previous.reason,.normal)
        XCTAssertEqual(previous.used,91)
        XCTAssertEqual(previous.endUpper,6400)
        XCTAssertEqual(previous.lastAt,1000)
        let afterLongGap = try reopened.record(sample(2000000,12,2500000))
        XCTAssertEqual(afterLongGap.closed.first?.reason,.unknown)
        XCTAssertTrue(afterLongGap.closed.first!.quality.contains(.possibleSkips))
        XCTAssertEqual(try reopened.cycles(scope:"account-A").count,3)
        XCTAssertEqual(afterLongGap.dashboard.averages[.weekly],93)
        XCTAssertEqual(try reopened.cycles(scope:"account-A",since:9900).count,2)
    }

    func testDifferentAccountsAndMissingWindowCannotCrossContaminate() throws {
        let store = try Ledger(file:file)
        let a = try store.record(sample(100,55,500,short:window(90,200,.fiveHours)))
        let b = try store.record(sample(120,1,700,scope:"B"))
        XCTAssertNil(b.dashboard.active[.fiveHours])
        let back = try store.record(sample(180,56,500))
        XCTAssertFalse(back.dashboard.available.contains(.fiveHours))
        XCTAssertEqual(back.dashboard.active[.fiveHours]?.used,90)
        XCTAssertEqual(try store.dashboard(scope:"B")?.active[.weekly]?.used,1)
        XCTAssertTrue(try store.points(scope:"B",cycle:a.dashboard.active[.weekly]!.id).isEmpty)
        XCTAssertEqual(try store.dashboard()?.scope,"account-A")
    }

    func testConcurrentDuplicateWriters() throws {
        let store = try Ledger(file: file)
        let url = file
        let reading = sample(100,13,3000)
        let failures = Errors()
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            do { _ = try Ledger(file:url).record(reading) }
            catch { failures.add(error) }
        }
        XCTAssertTrue(failures.errors.isEmpty)
        XCTAssertEqual(try store.dashboard()?.active[.weekly]?.count,1)
        _ = try store.record(sample(200,19,3000))
        _ = try store.record(sample(150,1,3500))
        XCTAssertEqual(try store.dashboard()?.active[.weekly]?.count,2)
        XCTAssertFalse(try XCTUnwrap(store.dashboard()).checking)
        XCTAssertTrue(try store.claimAlert("one",at:200))
        XCTAssertFalse(try Ledger(file:url).claimAlert("one",at:201))
        try store.releaseAlert("one")
        XCTAssertTrue(try store.claimAlert("one",at:202))
    }
}

private final class Errors: @unchecked Sendable {
    let lock = NSLock()
    var errors: [Error] = []
    func add(_ error: Error) { lock.withLock { errors.append(error) } }
}

extension LedgerTests {
    func testJitterAndV1UpgradeOnlyRepairDerivedOpenFlags() throws {
        let database = try Ledger(file:file)
        _ = try database.record(sample(100,40,3000))
        let next = try database.record(sample(160,41,3001))
        XCTAssertFalse(next.dashboard.active[.weekly]!.quality.contains(.moved))
        try database.db.execute("UPDATE cycles SET quality=quality|4")
        try database.db.execute("PRAGMA user_version=1")
        let newer = try Ledger(file:file)
        let active = try XCTUnwrap(newer.dashboard()?.active[.weekly])
        XCTAssertFalse(active.quality.contains(.moved))
        XCTAssertEqual(active.deadline,3001)
        XCTAssertEqual(try newer.points(scope:"account-A",cycle:active.id).map(\.reset),[3000,3001])
        XCTAssertEqual(try newer.db.rows("PRAGMA user_version") { $0.int(0) },[2])
        try newer.db.execute("PRAGMA user_version=100")
        XCTAssertThrowsError(try Ledger(file:file)) { XCTAssertEqual($0 as? MonitorError,.newerDatabase) }
    }

    func testMissingTimestampDoesNotEraseBoundaryAndOtherWindowContinues() throws {
        let database = try Ledger(file:file)
        _ = try database.record(sample(100,40,300))
        let unavailable = try database.record(sample(160,41,nil))
        XCTAssertNil(unavailable.dashboard.active[.weekly]?.deadline)
        let partial = try Ledger(file:file).record(sample(305,0,nil,short:window(19,1000,.fiveHours)))
        XCTAssertTrue(partial.closed.isEmpty)
        XCTAssertEqual(partial.dashboard.available,[.fiveHours])
        XCTAssertEqual(partial.dashboard.active[.fiveHours]?.used,19)
        let new = try database.record(sample(365,2,5000))
        XCTAssertEqual(new.closed.first?.used,41)
        XCTAssertEqual(new.closed.first?.reason,.normal)
    }

    func testFastRepeatsDoNotConfirmOrErasePending() throws {
        let database = try Ledger(file:file)
        _ = try database.record(sample(100,40,3000))
        _ = try database.record(sample(160,0,4000))
        let repeated = try database.record(sample(161,0,4000))
        XCTAssertTrue(repeated.dashboard.checking)
        XCTAssertTrue(repeated.accepted.isEmpty)
        let settled = try database.record(sample(167,0,4000))
        XCTAssertEqual(settled.closed.first?.endUpper,160)
        XCTAssertEqual(settled.closed.first?.reason,.early)
        XCTAssertEqual(settled.dashboard.active[.weekly]?.count,2)
    }
}

extension LedgerTests {
    func testOneWeekAtMinuteResolutionWithRestarts() throws {
        var database = try Ledger(file:file)
        let origin: Stamp = 1_750_000_000
        let minutes = WindowKind.weekly.rawValue
        for i in 0...minutes {
            if i % 1440 == 0 { database = try Ledger(file:file) }
            let at = origin + Stamp(i * 60)
            let weeklyDue = origin + Stamp(i / minutes + 1) * WindowKind.weekly.seconds
            let shortDue = origin + Stamp(i / 300 + 1) * WindowKind.fiveHours.seconds
            _ = try database.record(sample(at,(i % minutes) / 110,weeklyDue,
                                           short:window((i % 300) / 3,shortDue,.fiveHours)))
        }
        let history = try database.cycles(scope:"account-A")
        let weekly = Statistics(history,kind:.weekly)
        let short = Statistics(history,kind:.fiveHours)
        XCTAssertEqual(weekly.completed,1)
        XCTAssertEqual(weekly.normal,1)
        XCTAssertEqual(short.normal,33)
        XCTAssertEqual(short.average,99)
        XCTAssertEqual(weekly.high,91)
        XCTAssertEqual(history.reduce(0){ $0 + $1.count },(minutes + 1)*2)
        let firstWeek = try XCTUnwrap(history.first { $0.kind == .weekly && $0.reason == .normal })
        let points = try database.points(scope:"account-A",cycle:firstWeek.id)
        XCTAssertEqual(points.count,minutes)
        XCTAssertLessThan(Analytics.compact(points).count,200)
        XCTAssertEqual(try database.db.rows("PRAGMA integrity_check") { $0.text(0) },["ok"])
        XCTAssertEqual(try database.db.rows("PRAGMA foreign_key_check") { $0.text(0) },[])
    }
}

extension LedgerTests {
    func testFloatingFiveHourDeadlineFreezesOnFirstUseAndSurvivesRestart() throws {
        let db = try Ledger(file:file)
        func capture(_ at: Stamp,_ value: Int,_ reset: Stamp) -> Reading {
            sample(at,25,700000,short:window(value,reset,.fiveHours))
        }
        _ = try db.record(capture(1000,100,1100))
        let reset = try db.record(capture(1200,0,19200))
        XCTAssertEqual(reset.closed.first?.reason,.normal)
        _ = try db.record(capture(1261,0,19260))
        let idle = try XCTUnwrap(db.dashboard()?.active[.fiveHours])
        XCTAssertTrue(idle.waitingForUse)
        XCTAssertNil(idle.estimatedStart)
        XCTAssertNil(idle.fractionOfTimeLeft(at:1261))
        XCTAssertFalse(idle.quality.contains(.moved))
        let next = try Ledger(file:file).record(capture(23000,0,41000))
        XCTAssertTrue(next.closed.isEmpty)
        XCTAssertTrue(next.dashboard.active[.fiveHours]!.waitingForUse)
        let inUse = try db.record(capture(23060,2,41013))
        let active = try XCTUnwrap(inUse.dashboard.active[.fiveHours])
        XCTAssertEqual(active.id,idle.id)
        XCTAssertFalse(active.waitingForUse)
        XCTAssertEqual(active.estimatedStart,23013)
        XCTAssertEqual(active.startEarliest,23000)
        XCTAssertEqual(active.activeFirst,23060)
        XCTAssertEqual(active.initialDeadline,41013)
        XCTAssertEqual(active.originalReset,19200)
        XCTAssertGreaterThan(active.fractionOfTimeLeft(at:23060)!,0.99)
        let crossed = try db.record(capture(41020,0,59020))
        XCTAssertEqual(crossed.closed.count,1)
        XCTAssertEqual(crossed.closed.first?.used,2)
        XCTAssertEqual(crossed.closed.first?.initialDeadline,41013)
        let reopened = try Ledger(file:file)
        XCTAssertEqual(try reopened.cycles(scope:"account-A",kind:.fiveHours)[1],crossed.closed.first)
        XCTAssertEqual(try reopened.points(scope:"account-A",cycle:active.id).count,4)
        XCTAssertEqual(try reopened.cycles(scope:"account-A",kind:.weekly).count,1)
    }

    func testFixedUnusedDeadlineStillCountsAsRealCycle() throws {
        let db = try Ledger(file:file)
        _ = try db.record(sample(100,5,90000,short:window(0,18100,.fiveHours)))
        _ = try db.record(sample(160,5,90000,short:window(0,18100,.fiveHours)))
        XCTAssertFalse(try db.dashboard()!.active[.fiveHours]!.waitingForUse)
        let update = try db.record(sample(18101,6,90000,short:window(1,36100,.fiveHours)))
        XCTAssertEqual(update.closed.first?.reason,.normal)
        XCTAssertEqual(update.closed.first?.remaining,100)
    }
}
